;;; cmacs-clawtilla-schedule.el --- When standing work runs, as a calendar  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; Automation's Schedule page: a day, a week, a month, or what is coming
;; up.  Every time on it is in the DAEMON's zone, as its line says: a
;; routine at nine runs at nine where the fleet is, and a client that
;; showed it in the reader's zone would put it on the wrong day.
;;
;; Which days a view covers, what moving one step means, and how a run that
;; clawtilla did not track is worded all come from its schedule model.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-clawtilla-page)

(declare-function cmacs-clawtilla-section--draw "cmacs-clawtilla-section")
(declare-function cmacs-clawtilla-section--load "cmacs-clawtilla-section")
(defvar cmacs-clawtilla-section--reply)
(defvar cmacs-clawtilla-section--rows)
(defvar cmacs-clawtilla-section--page)
(defvar cmacs-clawtilla-section--agent)

(declare-function cmacs-clawtilla-routine-builder "cmacs-clawtilla-routine-builder")

(defvar-local cmacs-clawtilla-schedule--view 2)
(defvar-local cmacs-clawtilla-schedule--day nil
  "The day shown, (YEAR MONTH DAY), or nil for the daemon's today.")
(defvar-local cmacs-clawtilla-schedule--zone nil)
(defvar-local cmacs-clawtilla-schedule--marks nil
  "What conditional routines' checks answered, from `routine.history'.")

(defun cmacs-clawtilla-schedule--request (direction)
  "Return the request for this page's view, moved by DIRECTION."
  (let ((day cmacs-clawtilla-schedule--day))
    (cmacs-clawtilla-ask-parsed
     "schedule-request"
     :view cmacs-clawtilla-schedule--view
     :direction direction
     :zone cmacs-clawtilla-schedule--zone
     :year (nth 0 day) :month (nth 1 day) :day (nth 2 day)
     :agent cmacs-clawtilla-section--agent
     :disabled t)))

(defun cmacs-clawtilla-schedule--load (buffer conn &optional direction)
  "Fetch the schedule on CONN into the section BUFFER, moved by DIRECTION."
  (with-current-buffer buffer
    (let* ((request (cmacs-clawtilla-schedule--request (or direction 0)))
           (payload (mapcar (lambda (pair)
                              ;; The model's own payload, with its
                              ;; booleans put back: nil here is false.
                              (cons (car pair)
                                    (if (and (null (cdr pair))
                                             (memq (car pair)
                                                   '(include_disabled collapse)))
                                        :false
                                      (cdr pair))))
                            (seq-filter (lambda (pair)
                                          (or (cdr pair)
                                              (memq (car pair)
                                                    '(include_disabled
                                                      collapse))))
                                        (alist-get 'payload request)))))
      (setq cmacs-clawtilla-schedule--day
            (list (alist-get 'year request) (alist-get 'month request)
                  (alist-get 'day request)))
      (cmacs-clawtilla-request-both
       conn (alist-get 'kind request) payload
       (lambda (data text err)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (equal cmacs-clawtilla-section--page "schedule")
               (if err
                   (message "clawtilla: %s" err)
                 (setq cmacs-clawtilla-schedule--zone
                       (alist-get 'time_zone data))
                 (setq cmacs-clawtilla-section--reply
                       (cons (cons 'request request)
                             (cmacs-clawtilla-ask-parsed
                              "schedule" :reply (cons :json text))))
                 (cmacs-clawtilla-section--draw)
                 (cmacs-clawtilla-schedule--load-marks buffer conn))))))))))

(defun cmacs-clawtilla-schedule--load-marks (buffer conn)
  "Fetch what each conditional routine's checks answered, into BUFFER."
  (cmacs-clawtilla-request-both
   conn "routine.list" nil
   (lambda (data text err)
     (unless err
       (let ((raw (cmacs-clawtilla-faithful-get
                   (cmacs-clawtilla-faithful text) 'routines)))
         (seq-do-indexed
          (lambda (routine index)
            (let ((json (cmacs-clawtilla-faithful-text
                         (cmacs-clawtilla-faithful-get raw index)))
                  (id (alist-get 'id routine)))
              (when (and json
                         (cmacs-clawtilla-ask "condition-p"
                                              :routine (cons :json json)))
                (cmacs-clawtilla-request-raw
                 conn "routine.history" (list (cons 'id id) (cons 'limit 60))
                 (lambda (history problem)
                   (when (and (null problem) (buffer-live-p buffer))
                     (with-current-buffer buffer
                       (setf (alist-get id cmacs-clawtilla-schedule--marks
                                        nil nil #'equal)
                             (alist-get
                              'marks
                              (cmacs-clawtilla-ask-parsed
                               "condition-history"
                               :reply (cons :json history) :routine id
                               :zone cmacs-clawtilla-schedule--zone)))
                       (when (equal cmacs-clawtilla-section--page "schedule")
                         (cmacs-clawtilla-section--draw)))))))))
          (cmacs-clawtilla-get data 'routines)))))))

(defun cmacs-clawtilla-schedule--marks-on (day)
  "Return DAY's checks as a short string, or nil.  DAY is YYYY-MM-DD."
  (let ((checks 0) (fires 0))
    (dolist (entry cmacs-clawtilla-schedule--marks)
      (dolist (mark (cdr entry))
        (when (equal (alist-get 'day mark) day)
          (setq checks (1+ checks))
          (when (eq t (alist-get 'fired mark)) (setq fires (1+ fires))))))
    (when (> checks 0)
      (concat (format "%d check%s" checks (if (= checks 1) "" "s"))
              (if (> fires 0) (format ", %d fired" fires) "")))))

(defun cmacs-clawtilla-schedule--insert-row (row &optional level)
  "Insert the schedule ROW at LEVEL."
  (cmacs-clawtilla-insert-section
   :type 'sched-row :value row :level (or level 2)
   :heading
   (concat (cmacs-clawtilla-dim (format "%-14s" (or (alist-get 'when row) "")))
           " " (propertize (or (alist-get 'title row) "") 'face 'cmacs-clawtilla-agent
                           'help-echo (alist-get 'tooltip row))
           "  " (cmacs-clawtilla-dim (or (alist-get 'agent row) ""))
           "  " (propertize (or (alist-get 'status_label row) "")
                            'face (cmacs-clawtilla-page-tone-face
                                   (alist-get 'tone row)))
           (let ((counts (alist-get 'counts row)))
             (if counts (concat "  " (cmacs-clawtilla-dim counts)) "")))
   :body (lambda ()
           (dolist (text (list (alist-get 'source row)
                               (alist-get 'summary row)))
             (unless (or (null text) (string-empty-p text))
               (insert "        " (cmacs-clawtilla-dim text) "\n")))
           (dolist (child (alist-get 'children row))
             (cmacs-clawtilla-schedule--insert-row child 3)))))

(defun cmacs-clawtilla-schedule--days (rows)
  "Return ROWS grouped by day, an alist in order."
  (let (days)
    (dolist (row rows (nreverse days))
      (let* ((day (or (alist-get 'day row) ""))
             (entry (assoc day days)))
        (if entry
            (setcdr entry (append (cdr entry) (list row)))
          (push (list day row) days))))))

(defun cmacs-clawtilla-schedule--draw-month (days)
  "Draw a month grid of DAYS, from `cmacs-clawtilla-schedule--days'."
  (pcase-let* ((`(,year ,month ,_) cmacs-clawtilla-schedule--day)
               (request (alist-get 'request cmacs-clawtilla-section--reply))
               (from (or (alist-get 'from request)
                         (format "%04d-%02d-01" year month)))
               (time (encode-time (parse-time-string (concat from " 12:00"))))
               (today (format "%04d-%02d-%02d"
                              (alist-get 'today_year request)
                              (alist-get 'today_month request)
                              (alist-get 'today_day request))))
    (insert "  ")
    (dotimes (i 7)
      (insert (cmacs-clawtilla-dim
               (format "%-11s" (format-time-string
                                "%a" (time-add time (days-to-time i)))))))
    (insert "\n")
    (dotimes (week 6)
      (let ((cells (mapcar (lambda (i)
                             (let ((date (time-add time (days-to-time
                                                         (+ (* 7 week) i)))))
                               (list (format-time-string "%Y-%m-%d" date)
                                     (decoded-time-month (decode-time date))
                                     (decoded-time-day (decode-time date)))))
                           (number-sequence 0 6))))
        (when (seq-some (lambda (cell) (= (nth 1 cell) month)) cells)
          (insert "  ")
          (dolist (cell cells)
            (pcase-let* ((`(,iso ,m ,d) cell)
                         (count (apply #'+ (mapcar
                                            (lambda (row)
                                              (max 1 (or (alist-get 'count row) 1)))
                                            (cdr (assoc iso days)))))
                         (text (format "%2d %s" d
                                       (if (> count 0) (format "●%d" count) ""))))
              (insert (propertize (format "%-11s" text)
                                  'face (cond ((equal iso today)
                                               'cmacs-clawtilla-heading)
                                              ((/= m month) 'cmacs-clawtilla-dim)
                                              ((> count 0) 'default)
                                              (t 'cmacs-clawtilla-dim))
                                  'cmacs-clawtilla-day iso))))
          (insert "\n"))))
    (insert "\n")))

(defun cmacs-clawtilla-schedule--draw ()
  "Draw the Schedule page."
  (let* ((reply cmacs-clawtilla-section--reply)
         (rows (alist-get 'rows reply))
         (days (cmacs-clawtilla-schedule--days rows))
         (loose (alist-get 'unscheduled reply))
         (views (cmacs-clawtilla-ask-parsed "schedule-views")))
    (insert "  "
            (mapconcat #'identity
                       (seq-map-indexed
                        (lambda (label index)
                          (if (= index cmacs-clawtilla-schedule--view)
                              (propertize label 'face 'cmacs-clawtilla-heading)
                            (cmacs-clawtilla-dim label)))
                        views)
                       "  |  ")
            (pcase cmacs-clawtilla-schedule--day
              (`(,y ,m ,d)
               (concat "    " (propertize (format "%04d-%02d-%02d" y m d)
                                          'face 'bold)))
              (_ ""))
            "    " (cmacs-clawtilla-dim (or (alist-get 'zone reply) ""))
            "\n  " (cmacs-clawtilla-dim "v view · - back · + on · = today")
            "\n\n")
    (cond
     ((null reply) (insert "  " (cmacs-clawtilla-dim "asking the daemon…") "\n"))
     (t
      (when (= cmacs-clawtilla-schedule--view 2)
        (cmacs-clawtilla-schedule--draw-month days))
      (if (null days)
          (insert "  " (cmacs-clawtilla-dim "Nothing runs in this window")
                  "\n")
        (dolist (day days)
          (insert "  " (propertize (car day) 'face 'cmacs-clawtilla-team))
          (when-let* ((marks (cmacs-clawtilla-schedule--marks-on (car day))))
            (insert "  " (cmacs-clawtilla-dim marks)))
          (insert "\n")
          (mapc #'cmacs-clawtilla-schedule--insert-row (cdr day))))
      (when loose
        (insert "\n  " (propertize "Not on the calendar"
                                   'face 'cmacs-clawtilla-team)
                "\n")
        (mapc #'cmacs-clawtilla-schedule--insert-row loose))))))

(defun cmacs-clawtilla-schedule--move (direction)
  "Move the page by DIRECTION steps of its view."
  (unless (equal cmacs-clawtilla-section--page "schedule")
    (user-error "Only the Schedule page moves through days"))
  (cmacs-clawtilla-schedule--load (current-buffer)
                                  cmacs-clawtilla-connection direction))

(defun cmacs-clawtilla-schedule-next ()
  "Show the next day, week or month."
  (interactive)
  (cmacs-clawtilla-schedule--move 1))

(defun cmacs-clawtilla-schedule-previous ()
  "Show the previous day, week or month."
  (interactive)
  (cmacs-clawtilla-schedule--move -1))

(defun cmacs-clawtilla-schedule-today ()
  "Show today, where the daemon is."
  (interactive)
  (setq cmacs-clawtilla-schedule--day nil)
  (cmacs-clawtilla-schedule--move 0))

(defun cmacs-clawtilla-schedule-next-view ()
  "Show the next view: day, week, month, upcoming."
  (interactive)
  (setq cmacs-clawtilla-schedule--view
        (mod (1+ cmacs-clawtilla-schedule--view)
             (max 1 (length (cmacs-clawtilla-ask-parsed "schedule-views")))))
  (cmacs-clawtilla-schedule--move 0))

(defun cmacs-clawtilla-schedule-visit (row)
  "Open what the schedule ROW is: the task it ran as, or its routine."
  (cond
   ((alist-get 'task row)
    (cmacs-clawtilla-page-open "task" cmacs-clawtilla-connection nil nil
                               (alist-get 'task row)))
   ((alist-get 'routine row)
    (cmacs-clawtilla-routine-builder (alist-get 'routine row)
                                     cmacs-clawtilla-connection))
   (t (message "%s" (or (alist-get 'tooltip row) "Nothing more is known")))))

(provide 'cmacs-clawtilla-schedule)

;;; cmacs-clawtilla-schedule.el ends here
