;;; cmacs-lattice-board.el --- Dashboard and smart folders of Matrix -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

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

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; What the daemon computes for a home screen: the dashboards with their
;; widgets, the widgets of a room, and the smart folders, which are saved
;; queries in the room list.  They are kept in the Matrix account, so
;; lattice's own window shows the same.

;;; Code:

(require 'cmacs-lattice-page)
(require 'cmacs-lattice-chat)
(require 'cmacs-lattice-search)

(declare-function cmacs-lattice-menu-run "cmacs-lattice-menu" (line))

;;;; A widget's data

(defun cmacs-lattice-board--act (widget action)
  "Do ACTION of WIDGET."
  (let ((account cmacs-lattice-page-account)
        (room (cmacs-lattice--get 'room action))
        (uri (cmacs-lattice--get 'uri action))
        (command (cmacs-lattice--get 'command action))
        (text (cmacs-lattice--one-line (cmacs-lattice--get 'text action))))
    (when (or (not (cmacs-lattice--get 'confirm action))
              (y-or-n-p (format "%s? " text)))
      ;; the first kind is left out of the message like every first value
      (pcase (or (cmacs-lattice--get 'kind action) "open-room")
        ("open-room" (cmacs-lattice-open-room room account))
        ("open-event" (cmacs-lattice-open-event
                       room (cmacs-lattice--get 'event_id action) account))
        ("open-uri"
         (unless (string-match-p "\\`https?://" uri)
           (user-error "Not a web page: %s" (cmacs-lattice--one-line uri)))
         (browse-url uri))
        ("run-command" (cmacs-lattice-menu-run command))
        ("plugin" (cmacs-lattice-page-do
                   "board.act" nil :id (cmacs-lattice--get 'id widget)
                   :room (cmacs-lattice--get 'room widget)
                   :action (cmacs-lattice--get 'id action)
                   :payload (cmacs-lattice--get 'payload action)))))))

(defun cmacs-lattice-board--action (widget object)
  "Return a function that does the action of OBJECT of WIDGET, or nil."
  (when-let* ((action (cmacs-lattice--get 'action object)))
    (lambda () (cmacs-lattice-board--act widget action))))

(defun cmacs-lattice-board--bar (value top)
  "Return VALUE of TOP as a bar."
  (propertize (make-string (max 0 (round (* 30.0 (or value 0))
                                         (max top 0.0001)))
                           ?█)
              'face 'font-lock-keyword-face))

(defconst cmacs-lattice-board--sparks "▁▂▃▄▅▆▇█")

(defun cmacs-lattice-board--chart (data)
  "Insert the chart in DATA."
  (let* ((labels (cmacs-lattice--get 'labels data))
         (series (cmacs-lattice--get 'series data))
         (values (mapcan (lambda (s) (delq nil (copy-sequence
                                                (cmacs-lattice--get 'values
                                                                    s))))
                         series))
         (top (if values (apply #'max 0 values) 0))
         (low (if values (apply #'min 0 values) 0)))
    (if (or (member (cmacs-lattice--get 'chart_kind data)
                    '("line" "area" "sparkline"))
            (> (length labels) 24))
        (progn
          (dolist (s series)
            (insert "  "
                    (string-pad (truncate-string-to-width
                                 (cmacs-lattice--one-line
                                  (cmacs-lattice--get 'name s))
                                 16)
                                18)
                    (propertize
                     (mapconcat
                      (lambda (v)
                        (if (null v) " "
                          (string (aref cmacs-lattice-board--sparks
                                        (min 7 (max 0 (floor
                                                       (* 7.99 (- v low))
                                                       (max 0.0001
                                                            (- top low)))))))))
                      (cmacs-lattice--get 'values s) "")
                     'face 'font-lock-keyword-face)
                    "\n"))
          (cmacs-lattice-page-note
           (format "%s to %s, %g to %g"
                   (cmacs-lattice--one-line (car labels))
                   (cmacs-lattice--one-line (car (last labels))) low top)))
      (seq-do-indexed
       (lambda (label i)
         (dolist (s series)
           (let ((value (nth i (cmacs-lattice--get 'values s))))
             (insert (format "  %-22s %s %s\n"
                             (truncate-string-to-width
                              (cmacs-lattice--one-line
                               (if (cdr series)
                                   (format "%s, %s" label
                                           (cmacs-lattice--get 'name s))
                                 label))
                              22 nil nil "…")
                             (cmacs-lattice-board--bar value top)
                             (if value (format "%g" value) ""))))))
       labels))))

(defun cmacs-lattice-board--table (widget data)
  "Insert the table in DATA of WIDGET."
  (let* ((columns (cmacs-lattice--get 'columns data))
         (rows (cmacs-lattice--get 'rows data))
         (width (lambda (i)
                  (min 40 (apply #'max 1
                                 (mapcar
                                  (lambda (cells)
                                    (string-width (cmacs-lattice--one-line
                                                   (or (nth i cells) ""))))
                                  (cons columns
                                        (mapcar (lambda (row)
                                                  (cmacs-lattice--get 'cells
                                                                      row))
                                                rows)))))))
         (widths (mapcar width (number-sequence 0 (1- (length columns)))))
         (line (lambda (cells)
                 (string-join
                  (cl-mapcar (lambda (cell w)
                               (string-pad
                                (truncate-string-to-width
                                 (cmacs-lattice--one-line cell) w nil nil "…")
                                w))
                             cells widths)
                  "  "))))
    (insert "  " (propertize (funcall line columns) 'face 'bold) "\n")
    (dolist (row rows)
      (cmacs-lattice-page-item (funcall line (cmacs-lattice--get 'cells row))
                               (cmacs-lattice-board--action widget row)))))

(defun cmacs-lattice-board--data (widget)
  "Insert what WIDGET shows."
  (let* ((data (cmacs-lattice--get 'data widget))
         (text (cmacs-lattice--get 'text data)))
    (pcase (cmacs-lattice--get 'kind data)
      ('nil (cmacs-lattice-page-note
             (or (cmacs-lattice--get 'error widget) "Loading…")))
      ("stat"
       (insert "  " (propertize (cmacs-lattice--one-line text)
                                'face '(:height 1.6 :weight bold))
               " " (cmacs-lattice--one-line (cmacs-lattice--get 'label data)))
       (when-let* ((delta (cmacs-lattice--get 'delta data)))
         (insert "  "
                 (pcase (cl-signum (or (cmacs-lattice--get 'trend data) 0))
                   (1 "▲ ") (-1 "▼ ") (_ ""))
                 (cmacs-lattice--one-line delta)))
       (insert "\n"))
      ("progress"
       (let ((part (or (cmacs-lattice--get 'fraction data) 0)))
         (insert "  " (cmacs-lattice-board--bar part 1.0)
                 (propertize (make-string (max 0 (- 30 (round (* 30 part))))
                                          ?░)
                             'face 'cmacs-lattice-dim)
                 (format " %d%%  " (round (* 100 part)))
                 (cmacs-lattice--one-line (cmacs-lattice--get 'label data))
                 "\n")))
      ("table" (cmacs-lattice-board--table widget data))
      ("chart" (cmacs-lattice-board--chart data))
      ((or "list" "key_value" "links")
       (dolist (item (cmacs-lattice--get 'items data))
         (let ((time (or (cmacs-lattice--get 'time item) 0)))
           (cmacs-lattice-page-item
            (concat
             (truncate-string-to-width
              (cmacs-lattice--one-line (cmacs-lattice--get 'title item))
              60 nil nil "…")
             (mapconcat
              (lambda (key)
                (let ((s (cmacs-lattice--one-line
                          (cmacs-lattice--get key item))))
                  (if (string-empty-p s) ""
                    (concat "  " (propertize
                                  (truncate-string-to-width s 60 nil nil "…")
                                  'face (if (eq key 'badge)
                                            'cmacs-lattice-unread
                                          'cmacs-lattice-dim))))))
              '(value badge subtitle) "")
             (if (> time 0)
                 (concat "  " (propertize
                               (cmacs-lattice-rooms--time (* 1000 time))
                               'face 'cmacs-lattice-dim))
               ""))
            (cmacs-lattice-board--action widget item)))))
      (_ (dolist (line (split-string (cmacs-lattice-chat--clean text) "\n"))
           (insert "  " line "\n"))))
    (when-let* ((footer (cmacs-lattice--get 'footer data)))
      (cmacs-lattice-page-note (cmacs-lattice--one-line footer)))))

(defun cmacs-lattice-board--widget (widget)
  "Insert WIDGET: its title, on which RET changes it, and its data."
  (insert "\n")
  (cmacs-lattice-page-item
   (concat (propertize (cmacs-lattice--one-line
                        (cmacs-lattice--get 'title widget))
                       'face 'cmacs-lattice-group)
           (pcase (cmacs-lattice--get 'state widget)
             ("loading" " …") ("stale" "  (old)") (_ "")))
   (lambda () (cmacs-lattice-board--widget-menu widget))
   "RET: change this widget")
  (cmacs-lattice-board--data widget))

;;;; Changing widgets

(defun cmacs-lattice-board--read-fields (fields now)
  "Ask for the values of FIELDS; NOW is what they are.  Return an object."
  (let ((config (make-hash-table :test #'equal)))
    (dolist (field fields)
      (let* ((key (cmacs-lattice--get 'key field))
             (label (cmacs-lattice--one-line (cmacs-lattice--get 'label field)))
             (old (or (cmacs-lattice--get (intern key) now)
                      (cmacs-lattice--get 'default field) ""))
             (value
              (pcase (cmacs-lattice--get 'type field)
                ("toggle" (if (y-or-n-p (format "%s? " label)) "true"
                            "false"))
                ("choice" (completing-read
                           (format "%s: " label)
                           (cmacs-lattice--get 'choices field) nil t nil nil
                           old))
                (_ (read-string (format "%s: " label) old)))))
        (unless (string-empty-p value) (puthash key value config))))
    config))

(defun cmacs-lattice-board--with-types (room function)
  "Call FUNCTION with the types of widget there are, for ROOM or the board."
  (cmacs-lattice-request
   "board.types" (list :room room)
   (lambda (result error)
     (if error (message "lattice: %s" (plist-get error :message))
       (cmacs-lattice--soon function (cmacs-lattice--get 'types result))))))

(defun cmacs-lattice-board--add (room)
  "Ask for a widget and add it, to ROOM or, when nil, to the dashboard."
  (let ((buffer (current-buffer)))
    (cmacs-lattice-board--with-types
     room
     (lambda (types)
       (let* ((choices (mapcar (lambda (type)
                                 (cons (format "%s: %s"
                                               (cmacs-lattice--get 'name type)
                                               (cmacs-lattice--one-line
                                                (cmacs-lattice--get
                                                 'description type)))
                                       type))
                               types))
              (type (cdr (assoc (completing-read "Widget: " choices nil t)
                                choices)))
              (config (cmacs-lattice-board--read-fields
                       (cmacs-lattice--get 'fields type) nil))
              (every (and room (y-or-n-p "In every room? "))))
         (with-current-buffer buffer
           (cmacs-lattice-page-do "board.add" "Added" :room room
                                  :every_room every
                                  :type (cmacs-lattice--get 'id type)
                                  :config config)))))))

(defun cmacs-lattice-board--configure (widget)
  "Ask for the settings of WIDGET."
  (let ((buffer (current-buffer)) (room (cmacs-lattice--get 'room widget)))
    (cmacs-lattice-board--with-types
     room
     (lambda (types)
       (let ((type (cl-find (cmacs-lattice--get 'type widget) types
                            :test #'equal
                            :key (lambda (type)
                                   (cmacs-lattice--get 'id type)))))
         (unless type (user-error "What it shows is not there any more"))
         (let ((config (cmacs-lattice-board--read-fields
                        (cmacs-lattice--get 'fields type)
                        (cmacs-lattice--get 'config widget))))
           (with-current-buffer buffer
             (cmacs-lattice-page-do "board.change" "Changed" :room room
                                    :id (cmacs-lattice--get 'id widget)
                                    :config config))))))))

(defun cmacs-lattice-board--widget-menu (widget)
  "Ask what to do with WIDGET."
  (let* ((id (cmacs-lattice--get 'id widget))
         (room (cmacs-lattice--get 'room widget))
         (column (or (cmacs-lattice--get 'column widget) 0))
         (row (or (cmacs-lattice--get 'row widget) 0))
         (move (lambda (x y)
                 (lambda () (cmacs-lattice-page-do
                             "board.move" nil :id id
                             :column (max 0 (+ column x))
                             :row (max 0 (+ row y)))))))
    (cmacs-lattice-menu
     (format "%s: " (cmacs-lattice--one-line (cmacs-lattice--get 'title
                                                                 widget)))
     `(("Refresh" . ,(lambda () (cmacs-lattice-page-do "board.refresh" nil
                                                       :id id :room room)))
       ("Settings" . ,(lambda () (cmacs-lattice-board--configure widget)))
       ("Title" . ,(lambda ()
                     (cmacs-lattice-page-do
                      "board.change" nil :id id :room room
                      :title (read-string
                              "Title: " (cmacs-lattice--get 'title widget)))))
       ("How often it refreshes"
        . ,(lambda ()
             (cmacs-lattice-page-do
              "board.change" nil :id id :room room
              :refresh (read-number "Seconds (0: only by hand): "
                                    (or (cmacs-lattice--get 'refresh widget)
                                        0)))))
       ,@(unless room
           `(("Move up" . ,(funcall move 0 -1))
             ("Move down" . ,(funcall move 0 1))
             ("Move left" . ,(funcall move -1 0))
             ("Move right" . ,(funcall move 1 0))
             ("Size in lattice's window"
              . ,(lambda ()
                   (cmacs-lattice-page-do
                    "board.resize" nil :id id
                    :width (read-number "Columns: "
                                        (cmacs-lattice--get 'width widget))
                    :height (read-number
                             "Rows: " (cmacs-lattice--get 'height
                                                          widget)))))))
       ("Remove" . ,(lambda ()
                      (when (y-or-n-p "Remove this widget? ")
                        (cmacs-lattice-page-do "board.drop" "Removed"
                                               :id id :room room))))))))

(defun cmacs-lattice-board--take-widget (params)
  "Put the widget of PARAMS in the place of the one it was."
  (let* ((widget (cmacs-lattice--get 'widget params))
         (board (cmacs-lattice-page-get :board))
         (cell (cl-member (cmacs-lattice--get 'id widget)
                          (cmacs-lattice--get 'widgets board) :test #'equal
                          :key (lambda (w) (cmacs-lattice--get 'id w)))))
    (when cell (setcar cell widget))))

(defun cmacs-lattice-board--taker (method)
  "Return the entry that keeps the board METHOD brings."
  (cons method (lambda (params)
                 (setq cmacs-lattice-page--data
                       (plist-put cmacs-lattice-page--data :board params)))))

(defun cmacs-lattice-board--closing (method plist)
  "When this buffer goes, tell the daemon METHOD with PLIST."
  (add-hook 'kill-buffer-hook
            (lambda ()
              (when (cmacs-lattice-connected-p)
                (cmacs-lattice-request method plist #'ignore)))
            nil t))

;;;; The dashboard

(defun cmacs-lattice-board--draw ()
  "Draw the dashboard."
  (let* ((board (cmacs-lattice-page-get :board))
         (boards (cmacs-lattice--get 'boards board))
         (active (cmacs-lattice--get 'active board))
         (name (cmacs-lattice--get
                'name (cl-find active boards :test #'equal
                               :key (lambda (b) (cmacs-lattice--get 'id b))))))
    (cmacs-lattice-page-heading (format "Dashboard: %s"
                                        (cmacs-lattice--one-line name)))
    (cmacs-lattice-page-button "Add a widget"
                               (lambda () (cmacs-lattice-board--add nil)))
    (cmacs-lattice-page-button
     "Dashboards"
     (lambda ()
       (cmacs-lattice-menu
        "Dashboard: "
        (append
         (mapcar (lambda (b)
                   (cons (cmacs-lattice--one-line (cmacs-lattice--get 'name b))
                         (lambda () (cmacs-lattice-page-do
                                     "board.select" nil
                                     :id (cmacs-lattice--get 'id b)))))
                 boards)
         `(("+ a new one"
            . ,(lambda () (cmacs-lattice-page-do
                           "board.new" nil :name (read-string "Name: "))))
           ("+ rename this one"
            . ,(lambda () (cmacs-lattice-page-do
                           "board.rename" nil :id active
                           :name (read-string "Name: " name))))
           ,(when (cdr boards)
              `("+ delete this one"
                . ,(lambda ()
                     (when (yes-or-no-p (format "Delete %s? " name))
                       (cmacs-lattice-page-do "board.remove" nil
                                              :id active)))))
           ("+ as they were at first"
            . ,(lambda ()
                 (when (yes-or-no-p "Forget every change to the dashboards? ")
                   (cmacs-lattice-page-do "board.reset" nil)))))))))
    (dolist (widget (cl-sort
                     (copy-sequence (cmacs-lattice--get 'widgets board)) #'<
                     :key (lambda (w)
                            (+ (* 100 (or (cmacs-lattice--get 'row w) 0))
                               (or (cmacs-lattice--get 'column w) 0)))))
      (cmacs-lattice-board--widget widget))))

(defun cmacs-lattice-dashboard ()
  "Show the dashboard: widgets that say what waits for you."
  (interactive)
  (with-current-buffer
      (cmacs-lattice-page
       "dashboard" #'cmacs-lattice-board--draw
       :events (list (cmacs-lattice-board--taker "board.changed")
                     (cons "widget.changed"
                           #'cmacs-lattice-board--take-widget))
       :open (lambda () (cmacs-lattice-page-ask :board "board.open")))
    (cmacs-lattice-board--closing "board.close" nil)))

(defun cmacs-lattice-room-widgets (&optional room)
  "Show the widgets of ROOM, by default the one here."
  (interactive)
  (let ((room (or room (cmacs-lattice--room-here))))
    (with-current-buffer
        (cmacs-lattice-page
         "room widgets"
         (lambda ()
           (cmacs-lattice-page-heading
            (format "Widgets of %s"
                    (cmacs-lattice-room-name (or (cmacs-lattice-room room)
                                                 `((room_id . ,room))))))
           (cmacs-lattice-page-button
            "Add a widget" (lambda () (cmacs-lattice-board--add room)))
           (mapc #'cmacs-lattice-board--widget
                 (cmacs-lattice--get 'widgets (cmacs-lattice-page-get
                                               :board))))
         :events (list (cmacs-lattice-board--taker "board.room_changed")
                       (cons "widget.changed"
                             #'cmacs-lattice-board--take-widget))
         :open (lambda () (cmacs-lattice-page-ask :board "board.room"
                                                  :room room))
         :show #'pop-to-buffer)
      (cmacs-lattice-board--closing "board.room" nil))))

(defun cmacs-lattice-pin-query (query name)
  "Put QUERY on the dashboard as the widget NAME."
  (interactive
   (list (read-string "LQL: " (car cmacs-lattice-query-history)
                      'cmacs-lattice-query-history)
         (read-string "Name: ")))
  (cmacs-lattice-request "board.pin" (list :query query :name name)
                         (cmacs-lattice--done "It is on the dashboard")))

;;;; Smart folders

(defun cmacs-lattice-board--on-event (method params)
  "Keep the smart folders METHOD brings in PARAMS."
  (when (equal method "folders.changed")
    (setq cmacs-lattice--folders (cmacs-lattice--get 'folders params))
    (cmacs-lattice--changed 'rooms)))

(defun cmacs-lattice-board--on-change (what)
  "Ask for the smart folders when WHAT is a new connection."
  (cond
   ((not (cmacs-lattice-connected-p)) (setq cmacs-lattice--folders nil))
   ((eq what 'connection)
    (cmacs-lattice-request
     "folders.open" nil
     (lambda (result _error)
       (cmacs-lattice-board--on-event "folders.changed" result))))))

(add-hook 'cmacs-lattice-event-functions #'cmacs-lattice-board--on-event)
(add-hook 'cmacs-lattice-changed-functions #'cmacs-lattice-board--on-change)

(defun cmacs-lattice-board--read-folder (prompt)
  "Ask with PROMPT for a smart folder and return its id."
  (or (and (derived-mode-p 'cmacs-lattice-rooms-mode)
           (get-text-property (point) 'cmacs-lattice-folder))
      (let ((choices (mapcar (lambda (folder)
                               (cons (cmacs-lattice--get 'name folder)
                                     (cmacs-lattice--get 'id folder)))
                             cmacs-lattice--folders)))
        (unless choices
          (user-error "No smart folders; M-x cmacs-lattice-smart-folder-new"))
        (cdr (assoc (completing-read prompt choices nil t) choices)))))

(defun cmacs-lattice-board--folder (id)
  "Return the smart folder ID."
  (cl-find id cmacs-lattice--folders :test #'equal
           :key (lambda (folder) (cmacs-lattice--get 'id folder))))

(defun cmacs-lattice-smart-folder (id)
  "Open the smart folder ID: what its query finds now."
  (interactive (list (cmacs-lattice-board--read-folder "Smart folder: ")))
  (let ((folder (cmacs-lattice-board--folder id)))
    (cmacs-lattice-search--run (cmacs-lattice--get 'query folder) nil t)
    (cmacs-lattice-request "folders.seen" (list :id id) #'ignore)))

(defun cmacs-lattice-smart-folder-new (name query)
  "Make the smart folder NAME of QUERY, in LQL or quick-search words."
  (interactive (list (read-string "Name: ")
                     (read-string "Query (LQL, or from: has: ...): "
                                  (car cmacs-lattice-query-history)
                                  'cmacs-lattice-query-history)))
  (cmacs-lattice-request
   "folders.add" (list :name name :query (cmacs-lattice-search-to-lql query))
   (cmacs-lattice--done (format "%s is in the room list" name))))

(defun cmacs-lattice-smart-folder-edit (id)
  "Change the name or the query of the smart folder ID."
  (interactive (list (cmacs-lattice-board--read-folder "Change: ")))
  (let* ((folder (cmacs-lattice-board--folder id))
         (name (read-string "Name: " (cmacs-lattice--get 'name folder)))
         (query (read-string "Query: " (cmacs-lattice--get 'query folder))))
    (cmacs-lattice-request
     "folders.change"
     (list :id id :name name :query (cmacs-lattice-search-to-lql query))
     (cmacs-lattice--done "Changed"))))

(defun cmacs-lattice-smart-folder-delete (id)
  "Delete the smart folder ID; no message is deleted."
  (interactive (list (cmacs-lattice-board--read-folder "Delete: ")))
  (when (yes-or-no-p
         (format "Delete the smart folder %s? "
                 (cmacs-lattice--get 'name (cmacs-lattice-board--folder id))))
    (cmacs-lattice-request "folders.remove" (list :id id)
                           (cmacs-lattice--done "Deleted"))))

(defun cmacs-lattice-smart-folder-watch (id how)
  "Notify of what is new in the smart folder ID: HOW is on, quiet or off."
  (interactive (list (cmacs-lattice-board--read-folder "Watch: ")
                     (completing-read "Notify: " '("on" "quiet" "off")
                                      nil t)))
  (cmacs-lattice-request
   "folders.watch" (list :id id :enabled (not (equal how "off"))
                         :quiet (equal how "quiet"))
   (cmacs-lattice--done (format "Watching: %s" how))))

(provide 'cmacs-lattice-board)
;;; cmacs-lattice-board.el ends here
