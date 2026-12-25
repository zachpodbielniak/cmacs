;;; cmacs-lattice-search.el --- Finding messages and rooms -*- lexical-binding: t; -*-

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

;; Searching: a room, every room, attachments, or any LQL query, which the
;; daemon answers from its encrypted index.  Pinned messages, the threads
;; of a room and the public directory are here as well: they are all lists
;; of places to go.

;;; Code:

(require 'cmacs-lattice-page)
(require 'cmacs-lattice-chat)

(declare-function cmacs-lattice-room-preview "cmacs-lattice-room"
                  (room &optional via))

(defcustom cmacs-lattice-jump-limit 60
  "How many times older messages are loaded to reach a search result."
  :type 'integer :group 'cmacs-lattice)

;;;; Going to a message

(defun cmacs-lattice-open-event (room event &optional account)
  "Open ROOM of ACCOUNT at EVENT, loading older messages to reach it."
  (let ((buffer (cmacs-lattice-open-room room account)))
    (when event (cmacs-lattice-search--reach buffer event 0))
    buffer))

(defun cmacs-lattice-search--reach (buffer event tries)
  "Go to EVENT in BUFFER; TRIES times older messages were loaded."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((node (gethash event cmacs-lattice-chat--ids)))
        (cond
         (node
          (goto-char (ewoc-location node))
          (dolist (window (get-buffer-window-list buffer nil t))
            (set-window-point window (point))
            (with-selected-window window (recenter)))
          (pulse-momentary-highlight-region
           (point)
           (let ((next (ewoc-next cmacs-lattice-chat--ewoc node)))
             (if next (ewoc-location next) (1+ (point))))))
         ((>= tries cmacs-lattice-jump-limit)
          (message "lattice: that message is further back; %s"
                   "C-c C-o loads more"))
         ;; nothing has come yet, or there is no more of it
         ((and (> tries 3) (not cmacs-lattice-chat--older))
          (message "lattice: that message is not in the history here"))
         (t
          (let ((again (lambda ()
                         (run-at-time 0.1 nil #'cmacs-lattice-search--reach
                                      buffer event (1+ tries)))))
            (if (not cmacs-lattice-chat--older) (funcall again)
              (message "Loading older messages (%d)..." (1+ tries))
              (cmacs-lattice-request
               "timeline.load_older" (cmacs-lattice-chat--where :limit 100)
               (lambda (_result error)
                 (if error (cmacs-lattice-chat--say nil error)
                   (funcall again))))))))))))

;;;; Words to LQL

;; lattice does this in its library, for its own search field; the daemon
;; takes LQL.  The table is docs/search/quick-search.org there.

(defconst cmacs-lattice-search--kinds
  '(("image" . "image") ("images" . "image") ("photo" . "image")
    ("photos" . "image") ("picture" . "image") ("pictures" . "image")
    ("video" . "video") ("videos" . "video") ("audio" . "audio")
    ("file" . "file") ("files" . "file") ("sticker" . "sticker")
    ("stickers" . "sticker")))

(defun cmacs-lattice-search--quote (text)
  "Return TEXT as an LQL string."
  (concat "\"" (replace-regexp-in-string "[\\\"]" "\\\\\\&" text) "\""))

(defun cmacs-lattice-search--words (text)
  "Split TEXT into words; a phrase in quotes is one, with its prefix."
  (let ((at 0) (words nil))
    (while (string-match
            "\\(?:-?[^[:space:]\"]*\"[^\"]*\"\\|[^[:space:]]+\\)" text at)
      (push (match-string 0 text) words)
      (setq at (match-end 0)))
    (nreverse words)))

(defun cmacs-lattice-search--ago (value)
  "Return the LQL for the age VALUE: 30m, 12h, 7d, 2w or 1y."
  (unless (string-match "\\`\\([0-9]+\\)\\([mhdwy]\\)\\'" value)
    (user-error "How long ago is a number and m, h, d, w or y: since:7d"))
  (let ((n (string-to-number (match-string 1 value))))
    (pcase (match-string 2 value)
      ("w" (format "ago(%dd)" (* 7 n)))
      ("y" (format "ago(%dd)" (* 365 n)))
      (unit (format "ago(%d%s)" n unit)))))

(defun cmacs-lattice-search--condition (word)
  "Return the LQL condition of WORD."
  (let* ((plain (lambda (text) (string-replace "\"" "" text)))
         (split (and (string-match "\\`\\([a-z]+\\):\\(.+\\)\\'" word)
                     (cons (match-string 1 word) (match-string 2 word))))
         (value (and split (funcall plain (cdr split))))
         (quoted (and value (cmacs-lattice-search--quote value))))
    (pcase (car split)
      ("from" (format "sender == user(%s)" quoted))
      ("in" (format "room_id == room_id(%s)" quoted))
      ((or "has" "type")
       (cond ((equal value "media") "has_media")
             ((equal value "link") "contains(body, \"http\", TRUE)")
             ((assoc value cmacs-lattice-search--kinds)
              (format "kind == \"%s\""
                      (cdr (assoc value cmacs-lattice-search--kinds))))
             (t (user-error "has: takes image, video, audio, file, sticker, \
media or link"))))
      ("since" (concat "ts >= " (cmacs-lattice-search--ago value)))
      ("before" (concat "ts < " (cmacs-lattice-search--ago value)))
      ("is" (pcase value
              ((or "mine" "edited" "encrypted") value)
              ("thread" "is_not_null(thread)")
              (_ (user-error "is: takes mine, edited, encrypted or \
thread"))))
      (_ (let ((not (and (string-prefix-p "-" word) (> (length word) 1))))
           (format "%scontains(text, %s, TRUE)" (if not "not " "")
                   (cmacs-lattice-search--quote
                    (funcall plain (if not (substring word 1) word)))))))))

(defun cmacs-lattice-search-to-lql (text &optional room)
  "Return the LQL that finds what TEXT, words and prefixes, is about.
With ROOM only there.  Text that is a query already is left alone."
  (if (string-match-p "\\`\\s-*\\(?:fetch\\|data\\)\\_>\\|\\`\\s-*\\(?:\
messages\\|attachments\\|rooms\\|members\\)\\s-*\\(?:|\\|\\'\\)" text)
      text
    (let ((conditions (mapcar #'cmacs-lattice-search--condition
                              (cmacs-lattice-search--words text))))
      (when room
        (push (concat "room_id == " (cmacs-lattice-search--quote room))
              conditions))
      (concat "messages | filter " (string-join conditions " and ")
              " | limit 200 | fields ts, room, sender_name, body, kind, \
room_id, event_id"))))

;;;; Results

(defun cmacs-lattice-search--cells (row columns)
  "Return the text of ROW, whose COLUMNS are named."
  (let ((cells (cmacs-lattice--get 'cells row)) (out nil))
    (cl-mapc
     (lambda (column cell)
       (unless (member (cmacs-lattice--get 'name column)
                       '("event_id" "room_id" "mxc" "kind"))
         (push (truncate-string-to-width
                (cmacs-lattice--one-line (or cell "")) 100 nil nil "…")
               out)))
     columns cells)
    (string-join (nreverse out) "  ")))

(defun cmacs-lattice-search--draw-chart (result)
  "Draw the numbers of RESULT as bars."
  (let* ((columns (cmacs-lattice--get 'columns result))
         (at (lambda (name) (cl-position name columns :test #'equal
                                         :key (lambda (c) (cmacs-lattice--get
                                                           'name c)))))
         (y (funcall at (car (cmacs-lattice--get 'chart_y result))))
         (x (or (funcall at (cmacs-lattice--get 'chart_x result)) 0))
         (rows (cmacs-lattice--get 'rows result))
         (numbers (and y (mapcar (lambda (row)
                                   (or (nth y (cmacs-lattice--get 'numbers
                                                                  row))
                                       0))
                                 rows)))
         (top (and numbers (apply #'max 0 numbers))))
    (when (and top (> top 0))
      (cl-mapc (lambda (row number)
                 (insert (format "  %-24s %s %g\n"
                                 (truncate-string-to-width
                                  (cmacs-lattice--one-line
                                   (nth x (cmacs-lattice--get 'cells row)))
                                  24 nil nil "…")
                                 (propertize
                                  (make-string (max 0 (round (* 40.0 number)
                                                             top))
                                               ?█)
                                  'face 'font-lock-keyword-face)
                                 number)))
               rows numbers)
      t)))

(defun cmacs-lattice-search--copy-csv (_query result)
  "Copy RESULT as CSV."
  (let ((quote (lambda (cell)
                 (let ((text (or cell "")))
                   ;; a cell that starts like a formula is one to a
                   ;; spreadsheet, and the text is a stranger's
                   (when (string-match-p "\\`[=+@\t\r-]" text)
                     (setq text (concat "'" text)))
                   (if (string-match-p "[\",\r\n]" text)
                       (concat "\"" (string-replace "\"" "\"\"" text) "\"")
                     text)))))
    (kill-new
     (concat
      (mapconcat (lambda (c) (funcall quote (cmacs-lattice--get 'name c)))
                 (cmacs-lattice--get 'columns result) ",")
      "\n"
      (mapconcat (lambda (row)
                   (mapconcat quote (cmacs-lattice--get 'cells row) ","))
                 (cmacs-lattice--get 'rows result) "\n")
      "\n"))
    (message "Copied %d rows as CSV"
             (length (cmacs-lattice--get 'rows result)))))

(declare-function cmacs-lattice-pin-query "cmacs-lattice-board" (query name))
(declare-function cmacs-lattice-smart-folder-new "cmacs-lattice-board"
                  (name query))
(defconst cmacs-lattice-search--tools
  `(("Change it and run it again"
     . ,(lambda (query _result)
          (cmacs-lattice-query (cmacs-lattice-read-query
                                "LQL: " (cmacs-lattice-search-to-lql query)))))
    ("Copy the rows as CSV" . cmacs-lattice-search--copy-csv)
    ("Save it"
     . ,(lambda (query _result)
          (cmacs-lattice-save-query (cmacs-lattice-search-to-lql query)
                                    (read-string "Name: "))))
    ("Put it on the dashboard"
     . ,(lambda (query _result)
          (cmacs-lattice-pin-query (cmacs-lattice-search-to-lql query)
                                   (read-string "Name: "))))
    ("Make it a smart folder"
     . ,(lambda (query _result)
          (cmacs-lattice-smart-folder-new
           (read-string "Name: ") (cmacs-lattice-search-to-lql query)))))
  "What can be done with a query that ran: label to function.")

(defun cmacs-lattice-search--draw (query)
  "Draw the results of QUERY."
  (let* ((result (cmacs-lattice-page-get :result))
         (rows (cmacs-lattice--get 'rows result))
         (reach (cmacs-lattice-page-get :reach)))
    (cmacs-lattice-page-heading (format "Search: %s" query))
    (cond
     ((null result)
      (cmacs-lattice-page-note (if (cmacs-lattice-page-get :error)
                                   "The query did not run." "Searching...")))
     (t
      (cmacs-lattice-page-note
       (format "%d results in %d ms%s" (length rows)
               (or (cmacs-lattice--get 'elapsed_ms result) 0)
               (if-let* ((warning (cmacs-lattice--get 'warning result)))
                   (concat "; " (cmacs-lattice--one-line warning)) "")))
      (insert "\n")
      (unless (and (cmacs-lattice--get 'chart_kind result)
                   (cmacs-lattice-search--draw-chart result))
        (dolist (row rows)
          (let ((room (cmacs-lattice--get 'room row))
                (event (cmacs-lattice--get 'event_id row))
                (account cmacs-lattice-page-account))
            (cmacs-lattice-page-item
             (cmacs-lattice-search--cells row (cmacs-lattice--get 'columns
                                                                  result))
             (and room (lambda ()
                         (cmacs-lattice-open-event room event account)))))))))
    (when result
      (cmacs-lattice-page-heading "This query")
      (dolist (tool cmacs-lattice-search--tools)
        (cmacs-lattice-page-button
         (car tool) (lambda () (funcall (cdr tool) query result)))))
    (when reach
      (cmacs-lattice-page-heading "How far back")
      (let ((oldest (or (cmacs-lattice--get 'oldest reach) 0)))
        (cmacs-lattice-page-note
         (concat
          (if (> oldest 0)
              (format-time-string "Searched back to %e %B %Y"
                                  (seconds-to-time (/ oldest 1000.0)))
            "Nothing older is indexed yet")
          (if (> (or (cmacs-lattice--get 'unreadable reach) 0) 0)
              (format "; %d messages could not be decrypted"
                      (cmacs-lattice--get 'unreadable reach)) "")
          (if-let* ((why (cmacs-lattice--get 'error reach)))
              (concat "; " (cmacs-lattice--one-line why)) ""))))
      (cond
       ((cmacs-lattice--get 'fetching reach)
        (cmacs-lattice-page-button
         (format "Stop fetching (%d so far)"
                 (or (cmacs-lattice--get 'fetched reach) 0))
         (lambda () (cmacs-lattice-page-do
                     "reach.stop" nil :id (cmacs-lattice-page-get :id)))))
       ((cmacs-lattice--get 'can_fetch reach)
        (cmacs-lattice-page-button
         "Fetch and search older messages"
         (lambda () (cmacs-lattice-page-do
                     "reach.fetch" nil
                     :id (cmacs-lattice-page-get :id)))))))))

(defun cmacs-lattice-search--run (query room server)
  "Show the results of QUERY in ROOM, or everywhere; with SERVER ask it too."
  (let* ((id (and room (cmacs-lattice--id)))
         (mine (lambda (then)
                 (lambda (params)
                   (when (equal (cmacs-lattice--get 'id params) id)
                     (setq cmacs-lattice-page--data
                           (plist-put cmacs-lattice-page--data :reach
                                      (cmacs-lattice--get 'reach params)))
                     (when then (funcall then))))))
         (ask (lambda ()
                (cmacs-lattice-page-ask
                 :result "query.run" :room room :server server
                 :query (if server query
                          (cmacs-lattice-search-to-lql query room)))))
         (buffer
          (cmacs-lattice-page
           "search" (lambda () (cmacs-lattice-search--draw query))
           :events (and id `(("reach.changed" . ,(funcall mine nil))
                             ("reach.fetched" . ,(funcall mine ask))))
           :data (list :id id)
           :open (lambda ()
                   (funcall ask)
                   (when id
                     (cmacs-lattice-request
                      "reach.open" (list :account cmacs-lattice-page-account
                                         :id id :room room)
                      #'ignore))))))
    (when id
      (with-current-buffer buffer
        (add-hook 'kill-buffer-hook
                  (lambda ()
                    (when (cmacs-lattice-connected-p)
                      (cmacs-lattice-request "reach.close" (list :id id)
                                             #'ignore)))
                  nil t)))
    buffer))

(defun cmacs-lattice-search--here ()
  "Return the room of this buffer, or nil."
  (and (derived-mode-p 'cmacs-lattice-chat-mode) cmacs-lattice-chat--room))

(defun cmacs-lattice-search (words)
  "Search this room for WORDS, or every room outside of one.
WORDS may have prefixes: from:alice in:room has:image since:7d
before:2w is:mine -word \"a phrase\"."
  (interactive (list (read-string "Search (from: has: since: ...): ")))
  (when (string-blank-p words) (user-error "Nothing to search for"))
  (cmacs-lattice-search--run words (cmacs-lattice-search--here) nil))

(defun cmacs-lattice-search-all (words)
  "Search every room for WORDS; see `cmacs-lattice-search'."
  (interactive (list (read-string "Search every room: ")))
  (when (string-blank-p words) (user-error "Nothing to search for"))
  (cmacs-lattice-search--run words nil nil))

(defun cmacs-lattice-search-files (words)
  "Find attachments, with WORDS, in this room or in every one."
  (interactive (list (read-string "Find files: ")))
  (cmacs-lattice-search--run (string-trim (concat "has:media " words))
                             (cmacs-lattice-search--here) nil))

(defun cmacs-lattice-search--complete ()
  "Complete the query in the minibuffer: stages, sources, columns."
  (let* ((from (minibuffer-prompt-end)) (text (minibuffer-contents))
         (cursor (string-bytes (buffer-substring from (point))))
         (answer nil) (until (+ (float-time) 0.5)))
    (cmacs-lattice-request "query.complete" (list :query text :cursor cursor)
                           (lambda (result _error)
                             (setq answer (or result t))))
    (while (and (null answer) (< (float-time) until))
      (accept-process-output nil 0.01))
    (when-let* ((found (and (consp answer)
                            (cmacs-lattice--get 'completions answer))))
      (let* ((bytes (encode-coding-string text 'utf-8))
             (at (or (cmacs-lattice--get 'offset (car found)) 0))
             (end (+ at (or (cmacs-lattice--get 'length (car found)) 0)))
             (place (lambda (byte)
                      (+ from (length (decode-coding-string
                                       (substring bytes 0 byte) 'utf-8))))))
        (list (funcall place at) (funcall place end)
              (mapcar (lambda (one) (cmacs-lattice--get 'text one)) found)
              :annotation-function
              (lambda (text)
                (concat "  " (cmacs-lattice--one-line
                              (cmacs-lattice--get
                               'detail
                               (cl-find text found :test #'equal
                                        :key (lambda (one)
                                               (cmacs-lattice--get
                                                'text one))))))))))))

(defun cmacs-lattice-read-query (prompt &optional initial)
  "Read a query with PROMPT, starting with INITIAL; TAB completes."
  (minibuffer-with-setup-hook
      (lambda ()
        (add-hook 'completion-at-point-functions
                  #'cmacs-lattice-search--complete nil t)
        (use-local-map (make-composed-keymap
                        (define-keymap "TAB" #'completion-at-point)
                        (current-local-map))))
    (read-from-minibuffer prompt initial nil nil
                          'cmacs-lattice-query-history)))

(defun cmacs-lattice-query (query)
  "Run the LQL QUERY over every room, on the server too where it can."
  (interactive (list (cmacs-lattice-read-query "LQL: ")))
  (add-to-history 'cmacs-lattice-query-history query)
  (cmacs-lattice-search--run query nil t))

(defvar cmacs-lattice-query-history nil
  "The queries that were run, the last one first.")

(defun cmacs-lattice-query-again ()
  "Run one of the queries that were run before."
  (interactive)
  (unless cmacs-lattice-query-history (user-error "No query was run yet"))
  (cmacs-lattice-query (completing-read "Run again: "
                                        cmacs-lattice-query-history nil t)))

(defun cmacs-lattice-search--with-saved (function)
  "Call FUNCTION with the saved queries: an alist of name to query."
  (cmacs-lattice-request
   "config.list" nil
   (lambda (result error)
     (if error (message "lattice: %s" (plist-get error :message))
       (let ((option (cl-find "search.saved" (cmacs-lattice--get 'options
                                                                 result)
                              :test #'equal
                              :key (lambda (o) (cmacs-lattice--get 'key o)))))
         (cmacs-lattice--soon
          function
          (delq nil
                (mapcar (lambda (entry)
                          (when (string-match "\\`\\([^=]+?\\) *= *\\(.+\\)\\'"
                                              entry)
                            (cons (match-string 1 entry)
                                  (match-string 2 entry))))
                        (cmacs-lattice--get 'value option)))))))))

(defun cmacs-lattice-saved-queries ()
  "Run one of the saved queries."
  (interactive)
  (cmacs-lattice-search--with-saved
   (lambda (saved)
     (unless saved
       (user-error "No saved queries; M-x cmacs-lattice-save-query"))
     (cmacs-lattice-query
      (cdr (assoc (completing-read "Saved query: " saved nil t) saved))))))

(defun cmacs-lattice-save-query (query name)
  "Save QUERY as NAME; an empty QUERY deletes NAME."
  (interactive (list (read-string "LQL: " (car cmacs-lattice-query-history)
                                  'cmacs-lattice-query-history)
                     (read-string "Name: ")))
  (when (or (string-blank-p name) (string-search "=" name))
    (user-error "A name, without ="))
  (cmacs-lattice-search--with-saved
   (lambda (saved)
     (let ((rest (assoc-delete-all name (copy-sequence saved))))
       (cmacs-lattice-request
        "config.set"
        (list :key "search.saved"
              :values (vconcat
                       (mapcar (lambda (cell)
                                 (concat (car cell) " = " (cdr cell)))
                               (append rest
                                       (unless (string-blank-p query)
                                         (list (cons name query)))))))
        (cmacs-lattice--done (if (string-blank-p query) "Deleted"
                               (format "Saved as %s" name))))))))

(defun cmacs-lattice-index-room (days)
  "Index the messages of this room of the last DAYS, for searching."
  (interactive (list (read-number "Days back (0: everything here): " 0)))
  (cmacs-lattice-request
   "search.index_room" (list :account cmacs-lattice-chat--account
                             :room cmacs-lattice-chat--room :days days)
   (lambda (result error)
     (message "lattice: %s" (if error (plist-get error :message)
                              (format "%d messages indexed"
                                      (or (cmacs-lattice--get 'rows result)
                                          0)))))))

;;;; Pinned messages

(defun cmacs-lattice-pinned ()
  "Show the pinned messages of this room."
  (interactive)
  (let ((room (or (cmacs-lattice-search--here) (user-error "No room here")))
        (account cmacs-lattice-chat--account)
        (texts (make-hash-table :test #'equal)))
    (cmacs-lattice-page
     "pinned"
     (lambda ()
       (cmacs-lattice-page-heading "Pinned messages")
       (let ((ids (cmacs-lattice--get 'pinned
                                      (cmacs-lattice-page-get :details)))
             (buffer (current-buffer)))
         (unless ids (cmacs-lattice-page-note "None."))
         (dolist (id ids)
           (let ((event (gethash id texts)))
             (unless event
               (puthash id 'asked texts)
               (cmacs-lattice-request
                "timeline.fetch_event" (list :account account :room room
                                             :event_id id)
                (lambda (result _error)
                  (puthash id (or (cmacs-lattice--get 'event result) 'gone)
                           texts)
                  (cmacs-lattice-page-put buffer :fetched id))))
             (cmacs-lattice-page-item
              (cond
               ((consp event)
                (format "%s: %s"
                        (cmacs-lattice-chat--name event)
                        (cmacs-lattice--one-line
                         (cmacs-lattice--get 'body event))))
               ((eq event 'gone) "(it cannot be read)")
               (t "..."))
              (lambda () (cmacs-lattice-open-event room id account)))))))
     :account account
     :events `(("room.details"
                . ,(lambda (params)
                     (when (equal (cmacs-lattice--get 'room params) room)
                       (setq cmacs-lattice-page--data
                             (plist-put cmacs-lattice-page--data :details
                                        (cmacs-lattice--get 'details
                                                            params)))))))
     :open (lambda () (cmacs-lattice-page-ask :details "room.open"
                                              :room room)))))

;;;; Threads

(defun cmacs-lattice-threads ()
  "Show the threads of this room."
  (interactive)
  (let ((room (or (cmacs-lattice-search--here) (user-error "No room here")))
        (account cmacs-lattice-chat--account))
    (cmacs-lattice-page
     "threads"
     (lambda ()
       (cmacs-lattice-page-heading "Threads")
       (let ((threads (cmacs-lattice-page-get :threads)))
         (unless threads (cmacs-lattice-page-note "None yet."))
         (dolist (thread threads)
           (let ((root (cmacs-lattice--get 'root_id thread))
                 (unread (or (cmacs-lattice--get 'unread thread) 0)))
             (cmacs-lattice-page-item
              (concat
               (propertize
                (string-pad (cmacs-lattice-rooms--time
                             (cmacs-lattice--get 'latest_ms thread)) 7)
                'face 'cmacs-lattice-dim)
               (propertize
                (truncate-string-to-width
                 (cmacs-lattice--one-line
                  (cmacs-lattice--get 'root_preview thread)) 60 nil nil "…")
                'face (if (> unread 0) 'cmacs-lattice-unread 'default))
               (propertize
                (format "  %d replies%s"
                        (or (cmacs-lattice--get 'replies thread) 0)
                        (if (> unread 0) (format ", %d unread" unread) ""))
                'face 'cmacs-lattice-dim))
              (lambda () (cmacs-lattice-open-room room account root)))))))
     :account account
     :events `(("threads.list"
                . ,(lambda (params)
                     (when (equal (cmacs-lattice--get 'room params) room)
                       (setq cmacs-lattice-page--data
                             (plist-put cmacs-lattice-page--data :threads
                                        (cmacs-lattice--get 'threads
                                                            params)))))))
     :open (lambda ()
             (let ((where (list :account cmacs-lattice-page-account
                                :room room)))
               (cmacs-lattice-request "threads.open" where)
               (cmacs-lattice-request "threads.refresh" where #'ignore))))))

;;;; The public directory

(defun cmacs-lattice-directory (words &optional server)
  "Show public rooms that match WORDS; a prefix argument asks for SERVER."
  (interactive (list (read-string "Public rooms about: ")
                     (and current-prefix-arg
                          (read-string "On the server: "))))
  (let ((words (unless (string-blank-p words) words))
        (server (unless (or (null server) (string-blank-p server)) server)))
    (cmacs-lattice-page
     "directory"
     (lambda ()
       (cmacs-lattice-page-heading
        (format "Public rooms%s%s" (if words (format ": %s" words) "")
                (if server (format " on %s" server) "")))
       (let ((rooms (cmacs-lattice-page-get :rooms))
             (next (cmacs-lattice-page-get :next))
             (buffer (current-buffer)))
         (dolist (room rooms)
           (let ((id (cmacs-lattice--get 'room_id room)))
             (cmacs-lattice-page-item
              (concat
               (string-pad (format "%d" (or (cmacs-lattice--get
                                             'num_joined_members room) 0))
                           6 nil t)
               "  "
               (string-pad (truncate-string-to-width
                            (cmacs-lattice-room-name room) 32 nil nil "…")
                           33)
               (propertize (truncate-string-to-width
                            (cmacs-lattice--one-line
                             (cmacs-lattice--get 'topic room))
                            90 nil nil "…")
                           'face 'cmacs-lattice-dim))
              (lambda ()
                (cmacs-lattice-room-preview
                 (or (cmacs-lattice--get 'canonical_alias room) id)
                 (and server (list server)))))))
         (when next
           (insert "\n")
           (cmacs-lattice-page-button
            "More" (lambda ()
                     (cmacs-lattice-search--directory buffer words server
                                                      next))))))
     :open (lambda ()
             (setq cmacs-lattice-page--data nil)
             (cmacs-lattice-search--directory (current-buffer) words server
                                              nil)))))

(defun cmacs-lattice-search--directory (buffer words server since)
  "Ask for the rooms about WORDS on SERVER from SINCE on, for BUFFER."
  (with-current-buffer buffer
    (cmacs-lattice-request
     "account.directory" (list :account cmacs-lattice-page-account
                               :filter words :server server :since since
                               :limit 50)
     (lambda (result error)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (cmacs-lattice-page-put buffer :error
                                   (and error (plist-get error :message)))
           (unless error
             (cmacs-lattice-page-put buffer :next
                                     (cmacs-lattice--get 'next result))
             (cmacs-lattice-page-put
              buffer :rooms
              (append (cmacs-lattice-page-get :rooms)
                      (cmacs-lattice--get 'rooms result))))))))))

(provide 'cmacs-lattice-search)
;;; cmacs-lattice-search.el ends here
