;;; cmacs-clawtilla-lql.el --- The fleet as LQL sources  -*- lexical-binding: t; -*-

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

;; Every connected fleet as tables: clawt_agents, clawt_tasks,
;; clawt_usage, clawt_allowances, clawt_allowance_history, clawt_routines
;; and clawt_incidents.
;;
;; A source's rows are snapshotted on the editor's thread just before a
;; query runs, and a fleet answers when it answers, so a query never asks
;; one.  It reads what was last heard: each table is fetched in the
;; background, again when the daemon says something that would change it,
;; and again when a query finds it old.  Every row says how old in
;; `as_of'.  A fleet nobody queries is never asked: nothing is fetched
;; until a query names a table, nor after a while without one.
;;
;; A model sees no rows of these unless
;; `cmacs-clawtilla-lql-expose-to-agents' says so: what your agents cost
;; and what you asked them is not a thing to hand to any other one.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-lql)

(declare-function cmacs-clawtilla-request "cmacs-clawtilla" (conn kind &optional payload callback))
(declare-function cmacs-clawtilla-get "cmacs-clawtilla" (data &rest path))
(declare-function cmacs-clawtilla-connection-state "cmacs-clawtilla" (cl-x) t)
(declare-function cmacs-clawtilla-connection-name "cmacs-clawtilla" (cl-x) t)
(declare-function cmacs-clawtilla-connection-handle "cmacs-clawtilla" (cl-x) t)
(defvar cmacs-clawtilla-connections)
(defvar cmacs-lql-watch-agent-gated-sources)

(defgroup cmacs-clawtilla-lql nil
  "The clawtilla fleet as LQL sources."
  :group 'cmacs-lql
  :prefix "cmacs-clawtilla-lql-")

(defcustom cmacs-clawtilla-lql-expose-to-agents nil
  "Non-nil lets an agent's query read the fleet's tables.
They hold what your agents are doing, what you asked them and what they
cost.  Even then the rows pass your privacy rules."
  :type 'boolean)

(defcustom cmacs-clawtilla-lql-max-age 60
  "Seconds a table may be old before a query has it fetched again.
The query that finds it old still answers at once, from what it has."
  :type 'natnum)

(defcustom cmacs-clawtilla-lql-keep 900
  "Seconds after its last query that a table is still kept up to date."
  :type 'natnum)

(defcustom cmacs-clawtilla-lql-history-file
  (expand-file-name "cmacs/clawtilla-allowances.csv"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state"))
  "Where samples of the plan allowances are kept, for forecasting them.
Nil keeps them in memory only."
  :type '(choice (const :tag "Memory only" nil) file))

(defcustom cmacs-clawtilla-lql-history-max 5000
  "Most allowance samples kept."
  :type 'natnum)

;;;; What is fetched

(defvar cmacs-clawtilla-lql--tables (make-hash-table :test #'equal)
  "(HANDLE . FRAME) -> (AS-OF . DATA), what was last heard.")
(defvar cmacs-clawtilla-lql--asked (make-hash-table :test #'equal)
  "(HANDLE . FRAME) -> when a request for it went out, until it is answered.")
(defvar cmacs-clawtilla-lql--used (make-hash-table :test #'equal)
  "FRAME -> when a query last named a table of it.")
(defvar cmacs-clawtilla-lql--generation 0
  "Moves when anything in `cmacs-clawtilla-lql--tables' does.")

(defconst cmacs-clawtilla-lql--events
  '(("agent." "agent.list" "usage.summary") ("wait." "agent.list")
    ("task." "task.list") ("incident." "incident.list")
    ("routine." "routine.list") ("spending." "usage.summary")
    ("turn.ended" "usage.summary" "usage.providers")
    ("usage.providers_changed" "usage.providers"))
  "What an event, by the start of its kind, makes old.")

(defun cmacs-clawtilla-lql--connections ()
  "The fleets that answer."
  (and (boundp 'cmacs-clawtilla-connections)
       (cl-remove-if-not
        (lambda (c) (eq (cmacs-clawtilla-connection-state c) 'connected))
        cmacs-clawtilla-connections)))

(defun cmacs-clawtilla-lql--fetch (conn frame)
  "Ask CONN for FRAME, unless it has been asked and has not answered."
  (let* ((key (cons (cmacs-clawtilla-connection-handle conn) frame))
         (asked (gethash key cmacs-clawtilla-lql--asked)))
    (unless (and asked (< (- (float-time) asked) 30))
      (puthash key (float-time) cmacs-clawtilla-lql--asked)
      (condition-case nil
          (cmacs-clawtilla-request
           conn frame nil
           (lambda (data err)
             (remhash key cmacs-clawtilla-lql--asked)
             (unless err
               (puthash key (cons (float-time) data) cmacs-clawtilla-lql--tables)
               (cl-incf cmacs-clawtilla-lql--generation)
               (when (equal frame "usage.providers")
                 (cmacs-clawtilla-lql--sample conn data)))))
        (error (remhash key cmacs-clawtilla-lql--asked))))))

(defun cmacs-clawtilla-lql--fresh-p (key age)
  "Non-nil when what KEY names was heard less than AGE seconds ago."
  (let ((entry (gethash key cmacs-clawtilla-lql--tables)))
    (and entry (< (- (float-time) (car entry)) age))))

(defun cmacs-clawtilla-lql--wanted-p (frame)
  "Non-nil when a query named FRAME's table not long ago."
  (let ((used (gethash frame cmacs-clawtilla-lql--used)))
    (and used (< (- (float-time) used) cmacs-clawtilla-lql-keep))))

(defun cmacs-clawtilla-lql--refresh (frame)
  "Fetch FRAME from every fleet whose copy is old.  Returns at once."
  (dolist (conn (cmacs-clawtilla-lql--connections))
    (unless (cmacs-clawtilla-lql--fresh-p
             (cons (cmacs-clawtilla-connection-handle conn) frame)
             cmacs-clawtilla-lql-max-age)
      (cmacs-clawtilla-lql--fetch conn frame))))

(defvar cmacs-clawtilla-lql--late nil
  "(CONN . FRAME) pairs an event made old, fetched together a moment later.")

(defun cmacs-clawtilla-lql--on-event (conn kind _data)
  "Have CONN's tables fetched again that an event of KIND made old."
  (dolist (entry cmacs-clawtilla-lql--events)
    (when (string-prefix-p (car entry) kind)
      (dolist (frame (cdr entry))
        (when (cmacs-clawtilla-lql--wanted-p frame)
          (unless cmacs-clawtilla-lql--late
            (run-with-timer 1 nil #'cmacs-clawtilla-lql--fetch-late))
          (cl-pushnew (cons conn frame) cmacs-clawtilla-lql--late
                      :test #'equal))))))

(defun cmacs-clawtilla-lql--fetch-late ()
  "Fetch what `cmacs-clawtilla-lql--late' holds."
  (let ((pairs cmacs-clawtilla-lql--late))
    (setq cmacs-clawtilla-lql--late nil)
    (pcase-dolist (`(,conn . ,frame) pairs)
      (when (memq conn (cmacs-clawtilla-lql--connections))
        (cmacs-clawtilla-lql--fetch conn frame)))))

(defun cmacs-clawtilla-lql--on-state (conn state)
  "Have all of CONN's tables fetched again when STATE says events are missing."
  (when (eq state 'resync)
    (dolist (entry cmacs-clawtilla-lql--events)
      (cmacs-clawtilla-lql--on-event conn (car entry) nil))))

(add-hook 'cmacs-clawtilla-event-hook #'cmacs-clawtilla-lql--on-event)
(add-hook 'cmacs-clawtilla-state-hook #'cmacs-clawtilla-lql--on-state)

;;;; Rows

(defun cmacs-clawtilla-lql--withheld-p ()
  "Non-nil when whoever asks may not see the fleet.
Asked here as well as by the redaction, which is only run while the
privacy rules are on and cover tools: this does not depend on them."
  (and (not cmacs-clawtilla-lql-expose-to-agents)
       (or inhibit-interaction
           (bound-and-true-p cmacs-journal--in-tool-call)
           (bound-and-true-p cmacs-brigade-current-call))
       t))
(defvar cmacs-journal--in-tool-call)
(defvar cmacs-brigade-current-call)

(defun cmacs-clawtilla-lql--rows (frame member function)
  "The rows of FRAME from every fleet: FUNCTION of each entry of MEMBER.
FUNCTION is called with the entry and the whole reply, and returns a row
or a list of rows (a row is a plist); the fleet and the age are added."
  (puthash frame (float-time) cmacs-clawtilla-lql--used)
  (cmacs-clawtilla-lql--refresh frame)
  (cl-loop
   for conn in (cmacs-clawtilla-lql--connections)
   for entry = (gethash (cons (cmacs-clawtilla-connection-handle conn) frame)
                        cmacs-clawtilla-lql--tables)
   append
   (cl-loop for item in (append (cmacs-clawtilla-get (cdr entry) member) nil)
            append
            (let ((made (funcall function item (cdr entry))))
              (mapcar (lambda (row)
                        (append (list :fleet (cmacs-clawtilla-connection-name conn))
                                row (list :as_of (car entry))))
                      (if (keywordp (car made)) (list made) made))))))

(defun cmacs-clawtilla-lql--number (value)
  "VALUE when it is a number."
  (and (numberp value) value))

(defun cmacs-clawtilla-lql--time (value)
  "VALUE, a daemon's time in seconds or microseconds or ISO, as a time."
  (cond ((numberp value)
         (and (> value 0) (if (> value 100000000000) (/ value 1e6) value)))
        ((and (stringp value) (not (string-empty-p value))) value)))

(defun cmacs-clawtilla-lql--dollars (micros)
  "MICROS, millionths of a dollar, as dollars."
  (and (numberp micros) (/ micros 1e6)))

(defun cmacs-clawtilla-lql--agents ()
  "Rows of `clawt_agents'."
  (cmacs-clawtilla-lql--rows
   "agent.list" 'agents
   (lambda (a _)
     (list :id (alist-get 'id a) :name (alist-get 'name a)
           :state (alist-get 'state a) :activity (alist-get 'activity a)
           :busy (and (alist-get 'busy a) t)
           :team (alist-get 'team a) :provider (alist-get 'provider a)
           :model (alist-get 'model a) :computer (alist-get 'computer a)
           :ephemeral (and (alist-get 'ephemeral a) t)
           :mailbox (alist-get 'mailbox_depth a)
           :waiting (alist-get 'waits_pending a)
           :restarts (alist-get 'restarts a)))))

(defun cmacs-clawtilla-lql--task-rows ()
  "Rows of `clawt_tasks'."
  (cmacs-clawtilla-lql--rows
   "task.list" 'tasks
   (lambda (a _)
     (let ((created (cmacs-clawtilla-lql--time (alist-get 'created_at a)))
           (started (cmacs-clawtilla-lql--time (alist-get 'started_at a)))
           (finished (cmacs-clawtilla-lql--time (alist-get 'finished_at a))))
       (list :id (alist-get 'id a) :title (alist-get 'title a)
             :origin (alist-get 'origin a) :assignee (alist-get 'assignee a)
             :state (alist-get 'state a) :created created :started started
             :finished finished
             :seconds (and (numberp started) (numberp finished)
                           (- finished started))
             :depth (alist-get 'depth a))))))

(defun cmacs-clawtilla-lql--usage ()
  "Rows of `clawt_usage'."
  (cmacs-clawtilla-lql--rows
   "usage.summary" 'agents
   (lambda (a reply)
     (list :id (alist-get 'id a) :name (alist-get 'name a)
           :turns (alist-get 'turns a)
           :input_tokens (alist-get 'input_tokens a)
           :output_tokens (alist-get 'output_tokens a)
           :cost (cmacs-clawtilla-lql--dollars (alist-get 'cost_micros a))
           :last_turn (cmacs-clawtilla-lql--time (alist-get 'last_turn_at a))
           :state (alist-get 'state a)
           :fleet_cost (cmacs-clawtilla-lql--dollars
                        (cmacs-clawtilla-get reply 'total 'cost_micros))))))

(defun cmacs-clawtilla-lql--used-percent (w)
  "How much of W, an allowance window, is used, in percent.
A provider states either half; a balance states neither."
  (let ((used (alist-get 'percent w)) (left (alist-get 'remaining_percent w)))
    (cond ((numberp used) used)
          ((numberp left) (- 100 left)))))

(defun cmacs-clawtilla-lql--window (login w)
  "The row of W, a window of the plan allowance of LOGIN."
  (list :login (alist-get 'id login) :provider (alist-get 'provider login)
        :window (alist-get 'label w) :kind (alist-get 'kind w)
        :unit (alist-get 'unit w)
        :used_percent (cmacs-clawtilla-lql--used-percent w)
        :remaining_percent (let ((p (cmacs-clawtilla-lql--used-percent w)))
                             (and p (- 100 p)))
        :used (cmacs-clawtilla-lql--number (alist-get 'used w))
        :limit_ (cmacs-clawtilla-lql--number (alist-get 'limit w))
        :remaining (cmacs-clawtilla-lql--number (alist-get 'remaining w))
        :resets (cmacs-clawtilla-lql--time (alist-get 'reset_at w))))

(defun cmacs-clawtilla-lql--allowances ()
  "Rows of `clawt_allowances'."
  (cmacs-clawtilla-lql--rows
   "usage.providers" 'logins
   (lambda (login _)
     (mapcar (lambda (w) (cmacs-clawtilla-lql--window login w))
             (append (alist-get 'windows login) nil)))))

(defun cmacs-clawtilla-lql--routines ()
  "Rows of `clawt_routines'."
  (cmacs-clawtilla-lql--rows
   "routine.list" 'routines
   (lambda (a _)
     (list :id (alist-get 'id a) :agent (alist-get 'agent a)
           :kind (alist-get 'kind a) :enabled (and (alist-get 'enabled a) t)
           :schedule (alist-get 'expression a)
           :next_run (cmacs-clawtilla-lql--time (alist-get 'next_run a))
           :last_run (cmacs-clawtilla-lql--time (alist-get 'last_run a))
           :last_state (alist-get 'last_state a)
           :start_failures (alist-get 'start_failures a)
           :description (alist-get 'description a)))))

(defun cmacs-clawtilla-lql--incidents ()
  "Rows of `clawt_incidents'."
  (cmacs-clawtilla-lql--rows
   "incident.list" 'incidents
   (lambda (a _)
     (list :id (alist-get 'id a) :kind (alist-get 'kind a)
           :agent (alist-get 'agent a) :team (alist-get 'team a)
           :routine (alist-get 'routine a) :task (alist-get 'task a)
           :reason (alist-get 'reason a)
           :occurrences (alist-get 'occurrences a)
           :retries (alist-get 'retries a)
           :opened (cmacs-clawtilla-lql--time (alist-get 'opened_at a))
           :updated (cmacs-clawtilla-lql--time (alist-get 'updated_at a))
           :resolved (and (alist-get 'resolved a) t)))))

;;;; Allowance samples

(defvar cmacs-clawtilla-lql--history nil
  "Allowance samples, newest first: (TIME FLEET LOGIN WINDOW PERCENT RESETS).")
(defvar cmacs-clawtilla-lql--history-loaded nil)

(defun cmacs-clawtilla-lql--history-load ()
  "Read the kept samples, once."
  (unless cmacs-clawtilla-lql--history-loaded
    (setq cmacs-clawtilla-lql--history-loaded t)
    (when (and cmacs-clawtilla-lql-history-file
               (file-readable-p cmacs-clawtilla-lql-history-file))
      (with-temp-buffer
        (insert-file-contents cmacs-clawtilla-lql-history-file)
        (while (not (eobp))
          (let ((f (split-string (buffer-substring (point) (line-end-position)) ",")))
            (when (and (= (length f) 6) (> (string-to-number (car f)) 0))
              (push (list (string-to-number (nth 0 f))
                          (nth 1 f) (nth 2 f) (nth 3 f)
                          (string-to-number (nth 4 f))
                          (let ((r (string-to-number (nth 5 f)))) (and (> r 0) r)))
                    cmacs-clawtilla-lql--history)))
          (forward-line 1))))))

(defun cmacs-clawtilla-lql--plain (value)
  "VALUE as text that cannot break a line of the history file."
  (replace-regexp-in-string "[,\n\r]" " " (format "%s" (or value ""))))

(defun cmacs-clawtilla-lql--sample (conn data)
  "Keep the percentages in DATA, CONN's usage.providers."
  (cmacs-clawtilla-lql--history-load)
  (let ((now (float-time)) added)
    (dolist (login (append (cmacs-clawtilla-get data 'logins) nil))
      (dolist (w (append (alist-get 'windows login) nil))
        (when (cmacs-clawtilla-lql--used-percent w)
          (push (list now
                      (cmacs-clawtilla-lql--plain (cmacs-clawtilla-connection-name conn))
                      (cmacs-clawtilla-lql--plain (alist-get 'id login))
                      (cmacs-clawtilla-lql--plain (alist-get 'label w))
                      (cmacs-clawtilla-lql--used-percent w)
                      (cmacs-clawtilla-lql--time (alist-get 'reset_at w)))
                added))))
    (when added
      (setq cmacs-clawtilla-lql--history
            (seq-take (append added cmacs-clawtilla-lql--history)
                      cmacs-clawtilla-lql-history-max))
      (when-let* ((file cmacs-clawtilla-lql-history-file))
        (condition-case nil
            (let ((line (lambda (s)
                          (format "%.0f,%s,%s,%s,%s,%.0f\n" (nth 0 s) (nth 1 s)
                                  (nth 2 s) (nth 3 s) (nth 4 s) (or (nth 5 s) 0))))
                  (coding-system-for-write 'utf-8-unix))
              (make-directory (file-name-directory file) t)
              (with-file-modes #o600
                (if (and (file-exists-p file)
                         (< (file-attribute-size (file-attributes file))
                            (* 100 cmacs-clawtilla-lql-history-max)))
                    (write-region (mapconcat line added "") nil file t 'quiet)
                  (write-region (mapconcat line (reverse cmacs-clawtilla-lql--history) "")
                                nil file nil 'quiet))))
          (file-error nil))))))

(defun cmacs-clawtilla-lql--history-rows ()
  "Rows of `clawt_allowance_history', oldest first."
  (puthash "usage.providers" (float-time) cmacs-clawtilla-lql--used)
  (cmacs-clawtilla-lql--refresh "usage.providers")
  (cmacs-clawtilla-lql--history-load)
  (mapcar (lambda (s)
            (list :time (nth 0 s) :fleet (nth 1 s) :login (nth 2 s)
                  :window (nth 3 s) :used_percent (nth 4 s) :resets (nth 5 s)))
          (reverse cmacs-clawtilla-lql--history)))

;;;; The sources

(defun cmacs-clawtilla-lql--redaction (roles)
  "A redaction function for a source whose columns are ROLES."
  (lambda (rows)
    (and cmacs-clawtilla-lql-expose-to-agents
         (cmacs-lql-redact-rows rows roles))))

(defconst cmacs-clawtilla-lql--sources
  '(("clawt_agents" cmacs-clawtilla-lql--agents
     (("fleet" string) ("id" string) ("name" string) ("state" string)
      ("activity" string) ("busy" boolean) ("team" string) ("provider" string)
      ("model" string) ("computer" string) ("ephemeral" boolean) ("mailbox" int)
      ("waiting" int) ("restarts" int) ("as_of" timestamp))
     "The agents of every connected fleet.")
    ("clawt_tasks" cmacs-clawtilla-lql--task-rows
     (("fleet" string) ("id" string) ("title" string) ("origin" string)
      ("assignee" string) ("state" string) ("created" timestamp)
      ("started" timestamp) ("finished" timestamp) ("seconds" double)
      ("depth" int) ("as_of" timestamp))
     "The tasks of every connected fleet.")
    ("clawt_usage" cmacs-clawtilla-lql--usage
     (("fleet" string) ("id" string) ("name" string) ("turns" int)
      ("input_tokens" int) ("output_tokens" int) ("cost" double)
      ("last_turn" timestamp) ("state" string) ("fleet_cost" double)
      ("as_of" timestamp))
     "What each agent has used, in tokens and dollars.")
    ("clawt_allowances" cmacs-clawtilla-lql--allowances
     (("fleet" string) ("login" string) ("provider" string) ("window" string)
      ("kind" string) ("unit" string) ("used_percent" double)
      ("remaining_percent" double) ("used" double) ("limit_" double)
      ("remaining" double) ("resets" timestamp) ("as_of" timestamp))
     "The plan allowances, as the providers state them.")
    ("clawt_allowance_history" cmacs-clawtilla-lql--history-rows
     (("time" timestamp) ("fleet" string) ("login" string) ("window" string)
      ("used_percent" double) ("resets" timestamp))
     "Samples of the plan allowances, for forecasting them.")
    ("clawt_routines" cmacs-clawtilla-lql--routines
     (("fleet" string) ("id" string) ("agent" string) ("kind" string)
      ("enabled" boolean) ("schedule" string) ("next_run" timestamp)
      ("last_run" timestamp) ("last_state" string) ("start_failures" int)
      ("description" string) ("as_of" timestamp))
     "The routines of every connected fleet.")
    ("clawt_incidents" cmacs-clawtilla-lql--incidents
     (("fleet" string) ("id" string) ("kind" string) ("agent" string)
      ("team" string) ("routine" string) ("task" string) ("reason" string)
      ("occurrences" int) ("retries" int) ("opened" timestamp)
      ("updated" timestamp) ("resolved" boolean) ("as_of" timestamp))
     "What went wrong in every connected fleet."))
  "The fleet's tables: (NAME FUNCTION COLUMNS DESCRIPTION).")

(defun cmacs-clawtilla-lql-define-sources ()
  "Define the fleet's tables as LQL sources."
  (pcase-dolist (`(,name ,function ,columns ,doc) cmacs-clawtilla-lql--sources)
    (cmacs-lql-define-source
     name columns (lambda () (unless (cmacs-clawtilla-lql--withheld-p)
                               (funcall function)))
     doc
     (cmacs-clawtilla-lql--redaction
      ;; Names of things and states are plain; what people wrote is text.
      (mapcar (lambda (c)
                (cons (car c) (if (member (car c) '("title" "reason" "description" "name"))
                                  'text 'plain)))
              columns)))
    (cmacs-lql-set-source-generation
     name (lambda ()
            ;; Asking counts as use, so a watch keeps its table alive; the
            ;; minute bounds how long an old copy is called the newest.
            (list (cmacs-clawtilla-lql--withheld-p)
                  cmacs-clawtilla-lql-expose-to-agents
                  cmacs-clawtilla-lql--generation
                  (floor (float-time) (max 1 cmacs-clawtilla-lql-max-age)))))))

(with-eval-after-load 'cmacs-lql-watch
  (dolist (s cmacs-clawtilla-lql--sources)
    (add-to-list 'cmacs-lql-watch-agent-gated-sources
                 (cons (car s) 'cmacs-clawtilla-lql-expose-to-agents))))

(when (cmacs-lql-available-p)
  (cmacs-clawtilla-lql-define-sources))

(provide 'cmacs-clawtilla-lql)

;;; cmacs-clawtilla-lql.el ends here
