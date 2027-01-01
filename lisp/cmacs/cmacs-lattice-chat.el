;;; cmacs-lattice-chat.el --- One Matrix room -*- lexical-binding: t; -*-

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

;; A room, or a thread of one: the messages above, what you are writing
;; below them.  C-c C-c sends it and C-c C-k clears it; RET is a new line.
;;
;; What you write starts at the beginning of a line, under a heading of
;; its own, so that Evil's line commands (dd, cc, I, 0) work there as
;; anywhere.  A file is in it as a chip, a piece of text that stands for
;; the file: it goes where the text goes, is deleted like text, and is
;; sent with it.
;;
;; The daemon sends changes, not a transcript: an event at either end, a
;; new version of one, the state of a message being sent.  An edit, a
;; reaction or a redaction is an event that changes another row, and may
;; well come before it when history is loaded backwards.  So those are
;; kept in tables by the row they are about, and a row is drawn from its
;; event and the tables; nothing depends on the order.
;;
;; Everything drawn was written by strangers.  HTML goes through shr
;; with images, colours and fonts off, so nothing is fetched and nothing
;; can be made to look like something else.  An edit counts only when it
;; is by the author of what it edits.

;;; Code:

(require 'cmacs-lattice)
(require 'cmacs-lattice-rooms)
(require 'cmacs-evil)
(require 'dnd)
(require 'ewoc)
(require 'shr)

(defcustom cmacs-lattice-show-images t
  "Whether pictures are shown in the chat.
The daemon downloads and decrypts them."
  :type 'boolean :group 'cmacs-lattice)

(defcustom cmacs-lattice-image-width 420
  "The greatest width of a picture in the chat, in pixels."
  :type 'integer :group 'cmacs-lattice)

(defcustom cmacs-lattice-send-typing t
  "Whether others are told that you are typing."
  :type 'boolean :group 'cmacs-lattice)

(defface cmacs-lattice-sender '((t :inherit font-lock-function-name-face
                                   :weight bold))
  "The name above somebody's messages." :group 'cmacs-lattice)
(defface cmacs-lattice-own '((t :inherit font-lock-keyword-face
                                :weight bold))
  "Your own name above your messages." :group 'cmacs-lattice)
(defface cmacs-lattice-warning '((t :inherit warning))
  "A message that failed or cannot be trusted." :group 'cmacs-lattice)
(defface cmacs-lattice-prompt '((t :inherit shadow :extend t))
  "The line above what you write." :group 'cmacs-lattice)
(defface cmacs-lattice-file '((t :inherit link :box (:line-width -1)))
  "A file in a message you write." :group 'cmacs-lattice)

;; A row.  HEAD and DAY say whether the name and the date go above it.
(cl-defstruct (cmacs-lattice-row (:constructor cmacs-lattice-row--make))
  event state reason head day)

(defvar-local cmacs-lattice-chat--account nil)
(defvar-local cmacs-lattice-chat--room nil)
(defvar-local cmacs-lattice-chat--thread nil)
(defvar-local cmacs-lattice-chat--ewoc nil)
(defvar-local cmacs-lattice-chat--input nil "Where the input starts.")
(defvar-local cmacs-lattice-chat--ids nil "Event id to node.")
(defvar-local cmacs-lattice-chat--txns nil "Transaction id to node.")
(defvar-local cmacs-lattice-chat--edits nil "Event id to its edits.")
(defvar-local cmacs-lattice-chat--reactions nil "Event id to reactions.")
(defvar-local cmacs-lattice-chat--redacted nil "Ids that were redacted.")
(defvar-local cmacs-lattice-chat--threads nil "Root id to thread.")
(defvar-local cmacs-lattice-chat--polls nil "Event id to poll.")
(defvar-local cmacs-lattice-chat--receipts nil "User id to event id.")
(defvar-local cmacs-lattice-chat--previews nil "Event id to link preview.")
(defvar-local cmacs-lattice-chat--games nil "Event id to game.")
(defvar-local cmacs-lattice-chat--images nil "mxc address to image.")
(defvar-local cmacs-lattice-chat--members nil "The members, in order.")
(defvar-local cmacs-lattice-chat--older nil "Non-nil when there is more.")
(defvar-local cmacs-lattice-chat--loading nil)
(defvar-local cmacs-lattice-chat--typing nil "Who is typing.")
(defvar-local cmacs-lattice-chat--reply nil "The event answered next.")
(defvar-local cmacs-lattice-chat--editing nil "The event being edited.")
(defvar-local cmacs-lattice-chat--encrypted nil)
(defvar-local cmacs-lattice-chat--unverified nil)
(defvar-local cmacs-lattice-chat--unverified-key nil
  "The daemon's name for the sessions `cmacs-lattice-chat--unverified' is of.
Two sets of sessions can read the same.  Nil from an older daemon.")
(defvar-local cmacs-lattice-chat--unread nil
  "Non-nil when something came that was not marked read.")
(defvar-local cmacs-lattice-chat--told-typing nil
  "When the server was last told that the user is typing, or nil.")
(defvar-local cmacs-lattice-chat--typing-timer nil)
(defvar-local cmacs-lattice-chat--fully-read nil
  "The id of the last message read, as the server has it.")
(defvar-local cmacs-lattice-chat--marker nil
  "The id of the message the line \"New messages\" is drawn below.")
(defvar-local cmacs-lattice-chat--below 0
  "How many messages came below what the window shows.")
(defvar-local cmacs-lattice-chat--details nil
  "What the daemon says of the room: pinned messages and the like.")
(defvar cmacs-lattice-prefs--commands)
(defvar cmacs-lattice-chat-banner-functions nil
  "Called in a chat; each returns something for its header line, or nil.")

(defvar cmacs-lattice-chat--told nil
  "What the daemon was last told is on the screen.")

(defun cmacs-lattice-chat--where (&rest more)
  "Return the parameters that name this room, and MORE."
  (append (list :account cmacs-lattice-chat--account
                :room cmacs-lattice-chat--room
                :thread cmacs-lattice-chat--thread)
          more))

(defun cmacs-lattice-chat--say (_result error)
  "Say ERROR, if there is one."
  (when error (message "lattice: %s" (plist-get error :message))))

;;;; Drawing

(defmacro cmacs-lattice-chat--drawing (&rest body)
  "Run BODY, which changes the messages, keeping undo of the input."
  (declare (indent 0) (debug t))
  `(let ((before (marker-position cmacs-lattice-chat--input))
         (undo buffer-undo-list))
     (setq buffer-undo-list t)
     (unwind-protect
         (let ((inhibit-read-only t) (inhibit-modification-hooks t))
           (save-excursion ,@body))
       (setq buffer-undo-list
             (cmacs-lattice-chat--shift-undo
              undo (- cmacs-lattice-chat--input before))))))

(defun cmacs-lattice-chat--clean (text)
  "Return TEXT without what could reorder or hide other text."
  (replace-regexp-in-string
   "[\0-\10\13-\37\177\u200e\u200f\u202a-\u202e\u2066-\u2069]" ""
   (or text "")))

;; A member the daemon leaves out is its first value, and that is "text".
(defun cmacs-lattice-chat--kind (event)
  "Return what EVENT is, a string."
  (or (cdr (assq 'kind event)) "text"))

(defun cmacs-lattice-chat--name (event)
  "Return the name of the sender of EVENT."
  (let ((name (cmacs-lattice--one-line
               (cmacs-lattice--get 'sender_name event))))
    (if (string-empty-p name) (or (cmacs-lattice--get 'sender event) "You")
      name)))

(defun cmacs-lattice-chat--own-p (event)
  "Return non-nil when EVENT is the user's own."
  (or (null (cmacs-lattice--get 'sender event))
      (equal (cmacs-lattice--get 'sender event)
             cmacs-lattice-chat--account)))

(defun cmacs-lattice-chat--html (html)
  "Return HTML as text, or nil when this Emacs cannot parse it."
  (when (and html (fboundp 'libxml-parse-html-region)
             (< (length html) 200000))
    (let ((account cmacs-lattice-chat--account) (emoji nil))
     (with-temp-buffer
      ;; a custom emoji is found again by its number after rendering
      (setq html (replace-regexp-in-string
                  "<img[^>]*data-mx-emoticon[^>]*>"
                  (lambda (tag)
                    (save-match-data
                     (let ((mxc (and (string-match "src=\"\\(mxc://[^\"]+\\)\""
                                                  tag)
                                    (match-string 1 tag)))
                          (name (if (string-match
                                     "\\(?:alt\\|title\\)=\"\\([^\"<>]*\\)\""
                                     tag)
                                    (match-string 1 tag) ":emoji:")))
                      (push (cons mxc name) emoji)
                      (format "\uf8f0%d\uf8f1" (1- (length emoji))))))
                  (replace-regexp-in-string "[\uf8f0\uf8f1]" "" html) t t))
      ;; other pictures are not fetched: what they are called
      (setq html (replace-regexp-in-string
                  "<img[^>]*?\\(?:alt\\|title\\)=\"\\([^\"<>]*\\)\"[^>]*>"
                  "\\1" html))
      (insert (replace-regexp-in-string
               "<mx-reply>\\(?:.\\|\n\\)*?</mx-reply>" "" html))
      (let ((dom (libxml-parse-html-region (point-min) (point-max)))
            (shr-inhibit-images t)
            (shr-use-colors nil)
            (shr-use-fonts nil)
            (shr-fill-text nil)
            (shr-width 100000)
            (shr-bullet "• ")
            (inhibit-message t))
        (erase-buffer)
        (shr-insert-document dom)
        (setq emoji (vconcat (nreverse emoji)))
        (replace-regexp-in-string
         "\uf8f0\\([0-9]+\\)\uf8f1"
         (lambda (mark)
           (save-match-data
            (let* ((one (aref emoji (string-to-number (match-string 1 mark))))
                  (name (cmacs-lattice-chat--clean (cdr one)))
                  (picture (cmacs-lattice--avatar (car one) account)))
             (if (string-empty-p picture) name
               (propertize name 'display
                           (get-text-property 0 'display picture)
                           'help-echo name)))))
         (string-trim (cmacs-lattice-chat--clean (buffer-string)))
         t t))))))

(defun cmacs-lattice-chat--latest (event)
  "Return the newest version of EVENT: itself or an edit by its author."
  (let ((best event) (at -1))
    (dolist (edit (gethash (cmacs-lattice--get 'event_id event)
                           cmacs-lattice-chat--edits))
      (when (and (equal (cmacs-lattice--get 'sender edit)
                        (cmacs-lattice--get 'sender event))
                 (> (or (cmacs-lattice--get 'timestamp_ms edit) 0) at))
        (setq best edit
              at (or (cmacs-lattice--get 'timestamp_ms edit) 0))))
    best))

(defun cmacs-lattice-chat--redacted-p (event)
  "Return non-nil when EVENT was redacted."
  (or (equal (cmacs-lattice-chat--kind event) "redacted")
      (gethash (cmacs-lattice--get 'event_id event)
               cmacs-lattice-chat--redacted)))

(defun cmacs-lattice-chat--text (event)
  "Return the text of EVENT."
  (let* ((version (cmacs-lattice-chat--latest event))
         (body (cmacs-lattice-chat--clean
                (cmacs-lattice--get 'body version))))
    (or (cmacs-lattice-chat--html
         (cmacs-lattice--get 'formatted_body version))
        ;; the fallback quote of a reply, which is shown on its own line
        (if (cmacs-lattice--get 'reply_to event)
            (replace-regexp-in-string "\\`\\(?:> .*\n\\)+\n?" "" body)
          body))))

(defun cmacs-lattice-chat--media (event)
  "Return the line or the picture of EVENT, which has a file."
  (let* ((mxc (cmacs-lattice--get 'media_mxc event))
         (name (cmacs-lattice--one-line
                (or (cmacs-lattice--get 'media_filename event)
                    (cmacs-lattice--get 'body event))))
         (size (cmacs-lattice--get 'media_size event))
         (label (format "[%s %s%s]" (cmacs-lattice-chat--kind event) name
                        (if size (concat ", " (file-size-human-readable size))
                          "")))
         (image (and mxc (cmacs-lattice-chat--image event mxc))))
    (concat (if image (concat (propertize label 'display image) "\n") "")
            (propertize label 'face 'link 'mouse-face 'highlight
                        'help-echo "RET: save this file")
            (let ((text (cmacs-lattice--get 'body event)))
              (if (and text (cmacs-lattice--get 'media_filename event)
                       (not (equal text (cmacs-lattice--get 'media_filename
                                                            event))))
                  (concat "\n" (cmacs-lattice-chat--text event))
                "")))))

(defun cmacs-lattice-chat--poll (event)
  "Return the poll of EVENT as text."
  (let ((poll (gethash (cmacs-lattice--get 'event_id event)
                       cmacs-lattice-chat--polls)))
    (if (null poll) (cmacs-lattice-chat--text event)
      (concat
       "Poll: " (cmacs-lattice--one-line (cmacs-lattice--get 'question poll))
       (mapconcat (lambda (answer)
                    (format "\n  %s %s%s"
                            (if (member (cmacs-lattice--get 'id answer)
                                        (cmacs-lattice--get 'own poll))
                                "●" "○")
                            (cmacs-lattice--one-line
                             (cmacs-lattice--get 'text answer))
                            (if (cmacs-lattice--get 'results_visible poll)
                                (format " (%d)" (or (cmacs-lattice--get
                                                     'count answer) 0))
                              "")))
                  (cmacs-lattice--get 'answers poll))
       (if (cmacs-lattice--get 'ended poll) "\n  (ended)" "")))))

(defun cmacs-lattice-chat--game (event)
  "Return the game of EVENT as text."
  (let ((game (gethash (cmacs-lattice--get 'event_id event)
                       cmacs-lattice-chat--games)))
    (concat (cmacs-lattice-chat--text event) "\n"
            (propertize (format "[game, %d actions]"
                                (length (cmacs-lattice--get 'log game)))
                        'face 'link 'help-echo "RET: play"))))

(defun cmacs-lattice-chat--preview (event)
  "Return the preview of the link in EVENT, or nil."
  (when-let* ((preview (gethash (cmacs-lattice--get 'event_id event)
                                cmacs-lattice-chat--previews)))
    (let ((title (cmacs-lattice--one-line (cmacs-lattice--get 'title preview)))
          (text (cmacs-lattice--one-line
                 (cmacs-lattice--get 'description preview))))
      (propertize
       (concat "│ " (cmacs-lattice--avatar
                     (cmacs-lattice--get 'image_mxc preview)
                     cmacs-lattice-chat--account)
               (truncate-string-to-width title 80 nil nil "…")
               (if (string-empty-p text) ""
                 (concat "\n│ " (truncate-string-to-width text 160 nil nil
                                                          "…"))))
       'face 'cmacs-lattice-dim))))

(defun cmacs-lattice-chat--body (event)
  "Return what EVENT says, with faces."
  (let ((kind (cmacs-lattice-chat--kind event)))
    (cond
     ((cmacs-lattice-chat--redacted-p event)
      (propertize "(deleted)" 'face 'cmacs-lattice-dim))
     ((equal kind "encrypted-undecryptable")
      (propertize (concat "Cannot decrypt this message"
                          (let ((why (cmacs-lattice--one-line
                                      (cmacs-lattice--get 'body event))))
                            (if (string-empty-p why) "" (concat ": " why))))
                  'face 'cmacs-lattice-warning))
     ((cmacs-lattice--get 'media_mxc event)
      (cmacs-lattice-chat--media event))
     ((equal kind "poll") (cmacs-lattice-chat--poll event))
     ((equal kind "game") (cmacs-lattice-chat--game event))
     ((equal kind "location")
      (concat (cmacs-lattice-chat--text event) "\n"
              (propertize (concat "[" (cmacs-lattice--one-line
                                       (or (cmacs-lattice--get 'geo_uri event)
                                           "a place"))
                                  "]")
                          'face 'link 'help-echo "RET: show it on a map")))
     ((equal kind "emote")
      (concat "* " (cmacs-lattice-chat--name event) " "
              (cmacs-lattice-chat--text event)))
     ((member kind '("state" "call" "notice" "security-warning"))
      (let ((text (cmacs-lattice-chat--text event)))
        (add-face-text-property 0 (length text)
                                (if (equal kind "security-warning")
                                    'cmacs-lattice-warning
                                  'cmacs-lattice-dim)
                                t text)
        text))
     (t (cmacs-lattice-chat--text event)))))

(defun cmacs-lattice-chat--quote (event)
  "Return the line that says what EVENT answers, or nil."
  (when-let* ((id (cmacs-lattice--get 'reply_to event)))
    (let ((node (gethash id cmacs-lattice-chat--ids)))
      (propertize
       (if (null node) "┌ an earlier message"
         (let ((target (cmacs-lattice-row-event (ewoc-data node))))
           (truncate-string-to-width
            (format "┌ %s: %s" (cmacs-lattice-chat--name target)
                    (if (cmacs-lattice-chat--redacted-p target) "(deleted)"
                      (cmacs-lattice--one-line
                       (cmacs-lattice-chat--text target))))
            72 nil nil "…")))
       'face 'cmacs-lattice-dim))))

(defun cmacs-lattice-chat--member-name (user)
  "Return the name of USER in this room."
  (let ((name (cmacs-lattice--one-line
               (cmacs-lattice--get
                'display_name
                (cl-find user cmacs-lattice-chat--members :test #'equal
                         :key (lambda (m) (cmacs-lattice--get 'user_id m)))))))
    (if (string-empty-p name) user name)))

(defun cmacs-lattice-chat--readers-at (event)
  "Return the names of the others whose last read message is EVENT."
  (let ((id (cmacs-lattice--get 'event_id event)) (names nil))
    (when id
      (maphash (lambda (user at)
                 (when (and (equal at id)
                            (not (equal user cmacs-lattice-chat--account)))
                   (push (cmacs-lattice-chat--member-name user) names)))
               cmacs-lattice-chat--receipts))
    (sort names #'string<)))

(defun cmacs-lattice-chat--marks (row)
  "Return the small print after ROW's text."
  (let* ((event (cmacs-lattice-row-event row))
         (verdict (cmacs-lattice--get 'verification event))
         (marks nil))
    (when (and (not (cmacs-lattice-chat--redacted-p event))
               (not (eq (cmacs-lattice-chat--latest event) event)))
      (push "(edited)" marks))
    (pcase (cmacs-lattice-row-state row)
      ("failed" (push (propertize
                       (format "not sent%s"
                               (if-let* ((why (cmacs-lattice-row-reason row)))
                                   (concat ": " (cmacs-lattice--one-line why))
                                 ""))
                       'face 'cmacs-lattice-warning)
                      marks))
      ((and state (pred stringp) (guard (string-prefix-p "held-" state)))
       (push (propertize (if (equal state "held-maybe-sent")
                             "not sent, or sent when lattice closed"
                           "not sent before lattice closed")
                         'face 'cmacs-lattice-warning
                         'help-echo (substitute-command-keys
                                     "\\[cmacs-lattice-held-send] sends, \
\\[cmacs-lattice-held-discard] drops"))
             marks))
      ((and state (pred stringp) (guard (not (equal state "sent"))))
       (push (concat state "…") marks)))
    ;; what the daemon found out about the sender's session
    (when (and verdict (not (member verdict '("none" "verified"))))
      (push (propertize (concat "[" verdict "]")
                        'face 'cmacs-lattice-warning
                        'help-echo (cmacs-lattice--get 'verification_detail
                                                       event))
            marks))
    (when-let* ((readers (cmacs-lattice-chat--readers-at event)))
      (push (propertize (concat "✓ " (string-join
                                      (append (take 3 readers)
                                              (and (nthcdr 3 readers)
                                                   (list (format "%d more"
                                                                 (- (length readers)
                                                                    3)))))
                                      ", "))
                        'face 'cmacs-lattice-dim
                        'help-echo (concat "Read by "
                                           (string-join readers ", ")))
            marks))
    (when (and cmacs-lattice-chat--encrypted
               (not (cmacs-lattice--get 'encrypted event))
               (member (cmacs-lattice-chat--kind event)
                       '("text" "emote" "image" "file" "audio" "video")))
      (push (propertize "[not encrypted]" 'face 'cmacs-lattice-warning)
            marks))
    (if marks
        (concat " " (mapconcat (lambda (mark)
                                 (if (get-text-property 0 'face mark) mark
                                   (propertize mark 'face
                                               'cmacs-lattice-dim)))
                               (nreverse marks) " "))
      "")))

(defun cmacs-lattice-chat--reaction-line (event)
  "Return the reactions to EVENT on one line, or nil.
Those that are the user's own too are marked."
  (let ((found nil))
    (dolist (reaction (gethash (cmacs-lattice--get 'event_id event)
                               cmacs-lattice-chat--reactions))
      (push (if (cmacs-lattice-chat--own-p reaction) nil
              (cmacs-lattice-chat--name reaction))
            (alist-get (cmacs-lattice--one-line
                        (cmacs-lattice--get 'reaction_key reaction))
                       found nil nil #'equal)))
    (when found
      (mapconcat
       (lambda (cell)
         (let ((key (car cell)) (own (memq nil (cdr cell))))
           (propertize
            (format (if own "[%s %d]" " %s %d ")
                    (if (string-prefix-p "mxc://" key)
                        (let ((picture (cmacs-lattice--avatar
                                        key cmacs-lattice-chat--account)))
                          (if (string-empty-p picture) "emoji" picture))
                      (truncate-string-to-width key 20))
                    (length (cdr cell)))
            'face (if own 'cmacs-lattice-own 'cmacs-lattice-dim)
            'help-echo (mapconcat (lambda (name) (or name "you")) (cdr cell)
                                  ", "))))
       (nreverse found) " "))))

(defun cmacs-lattice-chat--new-below-p (event)
  "Return non-nil when what is below EVENT was not read before."
  (let ((id (cmacs-lattice--get 'event_id event)))
    (and id (equal id cmacs-lattice-chat--marker)
         (when-let* ((node (gethash id cmacs-lattice-chat--ids))
                     (next (ewoc-next cmacs-lattice-chat--ewoc node)))
           ;; one's own message is no news
           (not (cmacs-lattice-chat--own-p
                 (cmacs-lattice-row-event (ewoc-data next))))))))

(defun cmacs-lattice-chat--mark-new ()
  "Put the line \"New messages\" below the last message that was read."
  (unless (equal cmacs-lattice-chat--marker cmacs-lattice-chat--fully-read)
    (let ((old (gethash cmacs-lattice-chat--marker cmacs-lattice-chat--ids)))
      (setq cmacs-lattice-chat--marker cmacs-lattice-chat--fully-read)
      (cmacs-lattice-chat--drawing
        (cmacs-lattice-chat--redraw old)
        (cmacs-lattice-chat--redraw
         (gethash cmacs-lattice-chat--marker cmacs-lattice-chat--ids))))))

(defun cmacs-lattice-chat--draw (row)
  "Insert ROW."
  (let* ((event (cmacs-lattice-row-event row))
         (time (seconds-to-time
                (/ (or (cmacs-lattice--get 'timestamp_ms event) 0) 1000.0)))
         (thread (gethash (cmacs-lattice--get 'event_id event)
                          cmacs-lattice-chat--threads))
         (start (point)))
    (when (cmacs-lattice-row-day row)
      (insert (propertize (format-time-string "\n── %A, %e %B %Y ──\n" time)
                          'face 'cmacs-lattice-dim)))
    (when (cmacs-lattice-row-head row)
      (insert "\n"
              (cmacs-lattice--avatar
               (or (cmacs-lattice--get 'avatar_mxc event)
                   (and (cmacs-lattice-chat--own-p event)
                        (cmacs-lattice--get
                         'avatar_mxc
                         (cmacs-lattice--state cmacs-lattice-chat--account))))
               cmacs-lattice-chat--account)
              (propertize (cmacs-lattice-chat--name event) 'face
                          (if (cmacs-lattice-chat--own-p event)
                              'cmacs-lattice-own 'cmacs-lattice-sender)
                          'help-echo (cmacs-lattice--get 'sender event))
              " " (propertize (format-time-string "%H:%M" time)
                              'face 'cmacs-lattice-dim)
              "\n"))
    (let ((from (point)))
      (when-let* ((quote (and (not (cmacs-lattice-chat--redacted-p event))
                              (cmacs-lattice-chat--quote event))))
        (insert quote "\n"))
      (insert (cmacs-lattice-chat--body event)
              (cmacs-lattice-chat--marks row) "\n")
      (when-let* ((preview (and (not (cmacs-lattice-chat--redacted-p event))
                                (cmacs-lattice-chat--preview event))))
        (insert preview "\n"))
      (when-let* ((line (cmacs-lattice-chat--reaction-line event)))
        (insert line "\n"))
      (when (and thread (> (or (cmacs-lattice--get 'replies thread) 0) 0))
        (insert (propertize (format "└ thread, %d replies%s\n"
                                    (cmacs-lattice--get 'replies thread)
                                    (if (> (or (cmacs-lattice--get
                                                'unread thread) 0) 0)
                                        ", unread" ""))
                            'face 'link 'cmacs-lattice-thread t)))
      (add-text-properties from (point)
                           '(line-prefix "  " wrap-prefix "  ")))
    (when (cmacs-lattice-chat--new-below-p event)
      (insert (propertize "── New messages ──\n" 'face 'cmacs-lattice-mention)))
    (add-text-properties start (point)
                         '(read-only "The messages cannot be edited here"
                           front-sticky (read-only)
                           rear-nonsticky (read-only)))))

;;;; Rows

(defun cmacs-lattice-chat--shift-undo (undo by)
  "Return UNDO, a `buffer-undo-list', with its positions moved BY."
  (if (or (eq undo t) (= by 0)) undo
    (let ((move (lambda (pos) (if (< pos 0) (- pos by) (+ pos by)))))
      (mapcar (lambda (entry)
                (pcase entry
                  ((pred integerp) (funcall move entry))
                  (`(,(and beg (pred integerp)) . ,(and end (pred integerp)))
                   (cons (funcall move beg) (funcall move end)))
                  (`(,(and text (pred stringp)) . ,(and pos (pred integerp)))
                   (cons text (funcall move pos)))
                  (`(nil ,prop ,value ,beg . ,end)
                   `(nil ,prop ,value ,(funcall move beg)
                         . ,(funcall move end)))
                  (_ entry)))
              undo))))

(defun cmacs-lattice-chat--day (event)
  "Return the day of EVENT."
  (/ (+ (or (cmacs-lattice--get 'timestamp_ms event) 0)
        (* 1000 (car (current-time-zone))))
     86400000))

(defun cmacs-lattice-chat--place (node)
  "Work out whether NODE needs a name and a date; return non-nil if new."
  (let* ((row (ewoc-data node))
         (event (cmacs-lattice-row-event row))
         (before (ewoc-prev cmacs-lattice-chat--ewoc node))
         (prev (and before (cmacs-lattice-row-event (ewoc-data before))))
         (day (or (null prev) (/= (cmacs-lattice-chat--day prev)
                                  (cmacs-lattice-chat--day event))))
         (quiet '("state" "call" "security-warning"))
         (head (and (not (member (cmacs-lattice-chat--kind event) quiet))
                    (or day
                        (member (cmacs-lattice-chat--kind prev) quiet)
                        (not (equal (or (cmacs-lattice--get 'sender prev)
                                        cmacs-lattice-chat--account)
                                    (or (cmacs-lattice--get 'sender event)
                                        cmacs-lattice-chat--account)))
                        (> (- (or (cmacs-lattice--get 'timestamp_ms event) 0)
                              (or (cmacs-lattice--get 'timestamp_ms prev) 0))
                           600000)))))
    (unless (and (eq (and day t) (cmacs-lattice-row-day row))
                 (eq (and head t) (cmacs-lattice-row-head row)))
      (setf (cmacs-lattice-row-day row) (and day t)
            (cmacs-lattice-row-head row) (and head t))
      t)))

(defun cmacs-lattice-chat--redraw (node)
  "Draw NODE again."
  (when node (ewoc-invalidate cmacs-lattice-chat--ewoc node)))

(defun cmacs-lattice-chat--settle (node)
  "Draw NODE again if what is above it changed."
  (when (and node (cmacs-lattice-chat--place node))
    (cmacs-lattice-chat--redraw node)))

(defun cmacs-lattice-chat--index (node event)
  "Find NODE by the ids of EVENT."
  (when-let* ((id (cmacs-lattice--get 'event_id event)))
    (puthash id node cmacs-lattice-chat--ids))
  (when-let* ((txn (cmacs-lattice--get 'txn_id event)))
    (puthash txn node cmacs-lattice-chat--txns)))

(defun cmacs-lattice-chat--node (event)
  "Return the node of EVENT, which may be its local echo's, or nil."
  (or (gethash (cmacs-lattice--get 'event_id event) cmacs-lattice-chat--ids)
      (gethash (cmacs-lattice--get 'txn_id event)
               cmacs-lattice-chat--txns)))

(defun cmacs-lattice-chat--forget-reaction (id)
  "Drop the reaction ID; return the id of the message it was to, or nil."
  (let ((of nil))
    (maphash (lambda (target reactions)
               (when (cl-some (lambda (r)
                                (equal id (cmacs-lattice--get 'event_id r)))
                              reactions)
                 (setq of target)))
             cmacs-lattice-chat--reactions)
    (when of
      (puthash of (cl-remove-if
                   (lambda (r) (equal id (cmacs-lattice--get 'event_id r)))
                   (gethash of cmacs-lattice-chat--reactions))
               cmacs-lattice-chat--reactions))
    of))

(defun cmacs-lattice-chat--relate (event)
  "Keep EVENT, which changes another row; draw that one again."
  (let* ((target (cmacs-lattice--get 'relates_to event))
         (relation (cmacs-lattice--get 'relation event))
         (table (pcase relation
                  ("replace" cmacs-lattice-chat--edits)
                  ("annotation" cmacs-lattice-chat--reactions))))
    (cond
     ((equal relation "redaction")
      ;; of a reaction, that one goes and nothing is remembered: the
      ;; daemon takes one back and lists it again when a sync repeats it
      (let ((of (cmacs-lattice-chat--forget-reaction target)))
        (if of (setq target of)
          (puthash target t cmacs-lattice-chat--redacted))))
     (table
      (let ((same (lambda (other)
                    (cl-some (lambda (key)
                               (let ((mine (cmacs-lattice--get key event)))
                                 (and mine
                                      (equal mine (cmacs-lattice--get
                                                   key other)))))
                             '(event_id txn_id)))))
        (puthash target
                 (cons event (cl-remove-if same (gethash target table)))
                 table))))
    (cmacs-lattice-chat--redraw (gethash target cmacs-lattice-chat--ids))))

(defun cmacs-lattice-chat--add (event first &optional state)
  "Add EVENT at the end, or at the start if FIRST, in STATE."
  (let ((node (cmacs-lattice-chat--node event)))
    (cond
     ((not (member (or (cmacs-lattice--get 'relation event) "none")
                   '("none")))
      (cmacs-lattice-chat--relate event))
     ;; its thread shows it
     ((and (cmacs-lattice--get 'thread_root event)
           (null cmacs-lattice-chat--thread))
      nil)
     (node
      (let ((row (ewoc-data node)))
        ;; listed again as it is: a deletion that did not go through
        (remhash (cmacs-lattice--get 'event_id event)
                 cmacs-lattice-chat--redacted)
        (setf (cmacs-lattice-row-event row) event
              (cmacs-lattice-row-state row) state
              (cmacs-lattice-row-reason row) nil)
        (cmacs-lattice-chat--index node event)
        (cmacs-lattice-chat--place node)
        (cmacs-lattice-chat--redraw node)))
     (t
      (let ((row (cmacs-lattice-row--make :event event :state state)))
        ;; entered undrawn would draw it twice; the place is known at the
        ;; end already, and the start is always a day and a name
        (setq node (if first (ewoc-enter-first cmacs-lattice-chat--ewoc row)
                     (ewoc-enter-last cmacs-lattice-chat--ewoc row)))
        (cmacs-lattice-chat--index node event)
        (cmacs-lattice-chat--settle node)
        (when first
          (cmacs-lattice-chat--settle
           (ewoc-next cmacs-lattice-chat--ewoc node))))))))

(defun cmacs-lattice-chat--delete (node)
  "Remove NODE."
  (when node
    (let ((next (ewoc-next cmacs-lattice-chat--ewoc node))
          (event (cmacs-lattice-row-event (ewoc-data node))))
      (remhash (cmacs-lattice--get 'event_id event) cmacs-lattice-chat--ids)
      (remhash (cmacs-lattice--get 'txn_id event) cmacs-lattice-chat--txns)
      (ewoc-delete cmacs-lattice-chat--ewoc node)
      (cmacs-lattice-chat--settle next))))

(defun cmacs-lattice-chat--clear ()
  "Forget every message."
  (dolist (table '(cmacs-lattice-chat--ids cmacs-lattice-chat--txns
                   cmacs-lattice-chat--edits cmacs-lattice-chat--reactions
                   cmacs-lattice-chat--redacted cmacs-lattice-chat--threads
                   cmacs-lattice-chat--polls cmacs-lattice-chat--receipts
                   cmacs-lattice-chat--previews cmacs-lattice-chat--games))
    (set table (make-hash-table :test #'equal)))
  (ewoc-filter cmacs-lattice-chat--ewoc #'ignore))

(defun cmacs-lattice-chat--change (change)
  "Apply CHANGE, one of a timeline."
  (let* ((event (cmacs-lattice--get 'event change))
         (id (cmacs-lattice--get 'event_id change))
         (txn (cmacs-lattice--get 'txn_id change))
         (node (gethash txn cmacs-lattice-chat--txns)))
    (pcase (cmacs-lattice--get 'op change)
      ("append" (cmacs-lattice-chat--add event nil)
       (when-let* ((mark (gethash cmacs-lattice-chat--marker
                                  cmacs-lattice-chat--ids)))
         (cmacs-lattice-chat--redraw mark))
       (unless (cmacs-lattice-chat--own-p event)
         (setq cmacs-lattice-chat--unread t)
         (cl-incf cmacs-lattice-chat--below)))
      ("fully_read"
       (setq cmacs-lattice-chat--fully-read id)
       ;; where the line is stays put while the room is looked at
       (unless cmacs-lattice-chat--marker
         (setq cmacs-lattice-chat--marker id)
         (cmacs-lattice-chat--redraw (gethash id cmacs-lattice-chat--ids))))
      ("prepend" (cmacs-lattice-chat--add event t))
      ("echo" (cmacs-lattice-chat--add event nil "sending"))
      ("replace" (cmacs-lattice-chat--add event nil))
      ((or "send_state" "send_failed")
       (when node
         (let ((row (ewoc-data node))
               (reason (cmacs-lattice--get 'reason change)))
           (setf (cmacs-lattice-row-state row)
                 (or (cmacs-lattice--get 'state change) "failed"))
           (setf (cmacs-lattice-row-reason row) reason)
           (cmacs-lattice-chat--redraw node))))
      ;; what an earlier run of lattice did not send, and waits
      ("held"
       (when node
         (let ((held (cmacs-lattice--get 'held change)))
           (setf (cmacs-lattice-row-state (ewoc-data node))
                 (pcase held
                   ((or 'nil "none") "sending")
                   (_ (concat "held-" held))))
           (cmacs-lattice-chat--redraw node))))
      ("remove_echo" (cmacs-lattice-chat--delete node))
      ("remove" (cmacs-lattice-chat--delete
                 (gethash id cmacs-lattice-chat--ids)))
      ("clear" (cmacs-lattice-chat--clear))
      ("receipt"
       (let* ((user (cmacs-lattice--get 'user_id change))
              (old (gethash user cmacs-lattice-chat--receipts)))
         (if id (puthash user id cmacs-lattice-chat--receipts)
           (remhash user cmacs-lattice-chat--receipts))
         (unless (or (equal old id) (equal user cmacs-lattice-chat--account))
           (cmacs-lattice-chat--redraw (gethash old cmacs-lattice-chat--ids))
           (cmacs-lattice-chat--redraw
            (gethash id cmacs-lattice-chat--ids)))))
      ("preview"
       (puthash id (cmacs-lattice--get 'preview change)
                cmacs-lattice-chat--previews)
       (cmacs-lattice-chat--redraw (gethash id cmacs-lattice-chat--ids)))
      ("game" (cmacs-lattice-chat--take-game (cmacs-lattice--get 'game
                                                                 change)))
      ("thread"
       (let* ((thread (cmacs-lattice--get 'thread change))
              (root (cmacs-lattice--get 'root_id thread)))
         (puthash root thread cmacs-lattice-chat--threads)
         (cmacs-lattice-chat--redraw
          (gethash root cmacs-lattice-chat--ids))))
      ("poll"
       (let* ((poll (cmacs-lattice--get 'poll change))
              (of (cmacs-lattice--get 'event_id poll)))
         (puthash of poll cmacs-lattice-chat--polls)
         (cmacs-lattice-chat--redraw
          (gethash of cmacs-lattice-chat--ids)))))))

(defun cmacs-lattice-chat--take-game (game)
  "Keep GAME: what it is, or the actions that are new."
  (let* ((id (cmacs-lattice--get 'event_id game))
         (old (gethash id cmacs-lattice-chat--games))
         (log (cmacs-lattice--get 'log old))
         (known (mapcar (lambda (entry) (cmacs-lattice--get 'event_id entry))
                        log)))
    (dolist (entry (cmacs-lattice--get 'log game))
      (unless (member (cmacs-lattice--get 'event_id entry) known)
        (setq log (append log (list entry)))))
    (puthash id `((log . ,(sort (copy-sequence log)
                                (lambda (a b)
                                  (let ((x (cmacs-lattice--get 'ts a))
                                        (y (cmacs-lattice--get 'ts b)))
                                    (if (= x y)
                                        (string< (cmacs-lattice--get
                                                  'event_id a)
                                                 (cmacs-lattice--get
                                                  'event_id b))
                                      (< x y))))))
                  ,@(assq-delete-all 'log (copy-alist (or old game))))
             cmacs-lattice-chat--games)
    (cmacs-lattice-chat--redraw (gethash id cmacs-lattice-chat--ids))
    (run-hook-with-args 'cmacs-lattice-chat-game-functions
                        cmacs-lattice-chat--room id)))

(defvar cmacs-lattice-chat-game-functions nil
  "Called in the chat with the room and the id of a game that changed.")

;;;; Pictures

(defcustom cmacs-lattice-animate-images 10
  "How animated pictures play: for that many seconds, always (t), or not."
  :type '(choice (integer :tag "Seconds") (const :tag "Always" t)
                 (const :tag "Never" nil))
  :group 'cmacs-lattice)

(defun cmacs-lattice-chat--picture-came (mxc)
  "Draw the messages that show MXC, a picture of a person or an emoji."
  (dolist (buffer (cmacs-lattice-chat--buffers nil nil))
    (with-current-buffer buffer
      (cmacs-lattice-chat--drawing
        (ewoc-map
         (lambda (row)
           (let* ((event (cmacs-lattice-row-event row))
                  (id (cmacs-lattice--get 'event_id event)))
             (or (and (cmacs-lattice-row-head row)
                      (or (equal mxc (cmacs-lattice--get 'avatar_mxc event))
                          (cmacs-lattice-chat--own-p event)))
                 (string-search mxc (or (cmacs-lattice--get
                                         'formatted_body
                                         (cmacs-lattice-chat--latest event))
                                        ""))
                 (equal mxc (cmacs-lattice--get
                             'image_mxc
                             (gethash id cmacs-lattice-chat--previews)))
                 (cl-some (lambda (r)
                            (equal mxc (cmacs-lattice--get 'reaction_key r)))
                          (gethash id cmacs-lattice-chat--reactions)))))
         cmacs-lattice-chat--ewoc)))))

(add-hook 'cmacs-lattice-avatar-functions #'cmacs-lattice-chat--picture-came)

(defconst cmacs-lattice-chat--image-types
  '(("image/png" . png) ("image/jpeg" . jpeg) ("image/gif" . gif)
    ("image/webp" . webp))
  "The pictures that are shown.
No SVG and nothing guessed: the bytes are a stranger's.")

(defvar cmacs-lattice-chat-media-hidden-function #'ignore
  "Called with a room's id; non-nil when its pictures are not to be fetched.
See `cmacs-lattice-room-hide-media'.")

(defun cmacs-lattice-chat--image (event mxc)
  "Return the picture MXC of EVENT, asking for it when it is not here."
  (when (and cmacs-lattice-show-images (display-graphic-p)
             (not (funcall cmacs-lattice-chat-media-hidden-function
                           cmacs-lattice-chat--room))
             (member (cmacs-lattice-chat--kind event) '("image" "sticker")))
    (let ((image (gethash mxc cmacs-lattice-chat--images)))
      (cond
       ((consp image) image)
       (image nil)
       (t
        (puthash mxc 'asked cmacs-lattice-chat--images)
        (let ((buffer (current-buffer))
              (id (cmacs-lattice--get 'event_id event)))
          (cmacs-lattice--fetch
           cmacs-lattice-chat--account mxc (* 2 cmacs-lattice-image-width)
           (lambda (data type)
             (when-let* (((buffer-live-p buffer))
                         (data)
                         (kind (cdr (assoc type
                                           cmacs-lattice-chat--image-types)))
                         ((image-type-available-p kind)))
               (with-current-buffer buffer
                 (puthash mxc (create-image
                               data kind t
                               :max-width cmacs-lattice-image-width
                               :max-height cmacs-lattice-image-width)
                          cmacs-lattice-chat--images)
                 (cmacs-lattice-chat--drawing
                   (cmacs-lattice-chat--redraw
                    (gethash id cmacs-lattice-chat--ids)))
                 (let ((picture (gethash mxc cmacs-lattice-chat--images)))
                   (when (and cmacs-lattice-animate-images
                              (image-multi-frame-p picture))
                     (image-animate picture nil
                                    cmacs-lattice-animate-images))))))))
        nil)))))

(defun cmacs-lattice--fetch (account mxc width callback)
  "Fetch MXC for ACCOUNT, WIDTH pixels wide or, if nil, as it is.
CALLBACK is called with the bytes and their type, or with nil and why."
  (let ((parts nil))
    (cmacs-lattice-request
     "media.get" (list :account account :mxc mxc :width width :height width)
     (lambda (result error)
       (if error (funcall callback nil (plist-get error :message))
         (let ((size (cmacs-lattice--get 'size result))
               (type (cmacs-lattice--get 'mimetype result))
               (handle (cmacs-lattice--get 'handle result))
               (at 0))
           (cl-labels
               ((take (data)
                  (let ((bytes (base64-decode-string data)))
                    (push bytes parts)
                    (cl-incf at (length bytes))
                    (cond
                     ((or (null handle) (>= at size))
                      (funcall callback (apply #'concat (nreverse parts))
                               type))
                     ((= (length bytes) 0)
                      (funcall callback nil "the download stopped"))
                     (t
                      (cmacs-lattice-request
                       "media.read" (list :handle handle :offset at)
                       (lambda (more problem)
                         (if problem
                             (funcall callback nil
                                      (plist-get problem :message))
                           (take (cmacs-lattice--get 'data more))))))))))
             (take (cmacs-lattice--get 'data result)))))))))

(defun cmacs-lattice-chat-save-file (file)
  "Save the file of the message at point as FILE."
  (interactive
   (let ((event (cmacs-lattice-chat--at-point)))
     (unless (cmacs-lattice--get 'media_mxc event)
       (user-error "This message has no file"))
     (list (read-file-name
            "Save as: " nil nil nil
            ;; a stranger's name for it: the last part, and not hidden
            (string-remove-prefix
             "." (file-name-nondirectory
                  (cmacs-lattice--one-line
                   (or (cmacs-lattice--get 'media_filename event)
                       (cmacs-lattice--get 'body event) "file"))))))))
  (let ((event (cmacs-lattice-chat--at-point)))
    (when (and (file-exists-p file)
               (not (yes-or-no-p (format "Replace %s? " file))))
      (user-error "Not saved"))
    (cmacs-lattice--fetch
     cmacs-lattice-chat--account (cmacs-lattice--get 'media_mxc event) nil
     (lambda (data why)
       (if (null data) (message "lattice: %s" why)
         (let ((coding-system-for-write 'binary))
           (write-region data nil file nil 'quiet))
         (message "Saved %s" file))))))

;;;; What the daemon says

(defun cmacs-lattice-chat--buffers (account room)
  "Return the chat buffers of ROOM of ACCOUNT; of all rooms if nil."
  (cl-remove-if-not
   (lambda (buffer)
     (with-current-buffer buffer
       (and (derived-mode-p 'cmacs-lattice-chat-mode)
            (or (null account) (equal account cmacs-lattice-chat--account))
            (or (null room) (equal room cmacs-lattice-chat--room)))))
   (buffer-list)))

(defun cmacs-lattice-chat--on-event (method params)
  "Take the event METHOD with PARAMS."
  (when (member method '("timeline.changes" "members.splice" "room.typing"
                         "room.unverified" "room.details" "account.reset"))
    (let ((thread (cmacs-lattice--get 'thread params)))
      (dolist (buffer (cmacs-lattice-chat--buffers
                       (cmacs-lattice--get 'account params)
                       (cmacs-lattice--get 'room params)))
        (with-current-buffer buffer
          (pcase method
            ("timeline.changes"
             (when (equal thread cmacs-lattice-chat--thread)
               (cmacs-lattice-chat--drawing
                 (mapc #'cmacs-lattice-chat--change
                       (cmacs-lattice--get 'changes params)))
               (setq cmacs-lattice-chat--older
                     (cmacs-lattice--get 'older params))
               (cmacs-lattice-chat--look)))
            ("members.splice"
             (let* ((splice (cmacs-lattice--get 'splice params))
                    (at (min (or (cmacs-lattice--get 'position splice) 0)
                             (length cmacs-lattice-chat--members))))
               (setq cmacs-lattice-chat--members
                     (append
                      (take at cmacs-lattice-chat--members)
                      (cmacs-lattice--get 'added splice)
                      (nthcdr (+ at (or (cmacs-lattice--get 'removed splice)
                                        0))
                              cmacs-lattice-chat--members)))))
            ("room.typing"
             (setq cmacs-lattice-chat--typing
                   (cmacs-lattice--get 'label params)))
            ("room.unverified"
             (when (equal thread cmacs-lattice-chat--thread)
               (setq cmacs-lattice-chat--unverified
                     (cmacs-lattice--get 'description params)
                     cmacs-lattice-chat--unverified-key
                     (cmacs-lattice--get 'key params))))
            ("room.details"
             (setq cmacs-lattice-chat--details
                   (cmacs-lattice--get 'details params))
             ;; encryption is turned on once, maybe while this is open; it
             ;; is never turned off, so nothing here takes it back
             (when (and (cmacs-lattice--get 'encrypted
                                            cmacs-lattice-chat--details)
                        (not cmacs-lattice-chat--encrypted))
               (setq cmacs-lattice-chat--encrypted t)
               (cmacs-lattice-chat--drawing
                 (ewoc-refresh cmacs-lattice-chat--ewoc))))
            ("account.reset" (cmacs-lattice-chat--open)))
          (force-mode-line-update))))))

(defun cmacs-lattice-chat--open ()
  "Ask for this buffer's timeline, now and from now on."
  (when (cmacs-lattice-connected-p)
    (cmacs-lattice-chat--drawing (cmacs-lattice-chat--clear))
    (setq cmacs-lattice-chat--members nil
          cmacs-lattice-chat--loading nil
          cmacs-lattice-chat--marker nil
          cmacs-lattice-chat--fully-read nil
          cmacs-lattice-chat--below 0)
    (let ((buffer (current-buffer)))
      (cmacs-lattice-request
       "timeline.open" (cmacs-lattice-chat--where)
       (lambda (result error)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (if error (cmacs-lattice-chat--say nil error)
               (setq cmacs-lattice-chat--encrypted
                     (cmacs-lattice--get 'encrypted result)
                     cmacs-lattice-chat--unverified
                     (cmacs-lattice--get 'unverified result)
                     cmacs-lattice-chat--unverified-key
                     (cmacs-lattice--get 'unverified_key result)
                     cmacs-lattice-chat--typing
                     (cmacs-lattice--get 'typing result))
               ;; the marks depend on whether the room is encrypted
               (cmacs-lattice-chat--drawing
                 (ewoc-refresh cmacs-lattice-chat--ewoc))
               (setq cmacs-lattice-chat--unread t)
               (cmacs-lattice-chat--look)
               (force-mode-line-update)))))))
    (cmacs-lattice-request "room.open"
                           (list :account cmacs-lattice-chat--account
                                 :room cmacs-lattice-chat--room)
                           #'ignore)
    (cmacs-lattice-request "members.open"
                           (list :account cmacs-lattice-chat--account
                                 :room cmacs-lattice-chat--room)
                           #'ignore)))

(defun cmacs-lattice-chat--changed (what)
  "Open the rooms again when WHAT is a new connection."
  (when (and (eq what 'connection) (cmacs-lattice-connected-p))
    (dolist (buffer (cmacs-lattice-chat--buffers nil nil))
      (with-current-buffer buffer (cmacs-lattice-chat--open)))
    (setq cmacs-lattice-chat--told nil)
    (cmacs-lattice-chat--tell)))

;;;; What the user sees

(defun cmacs-lattice-chat--focused-p ()
  "Return non-nil unless the selected frame is known to lack the focus."
  (frame-focus-state))

(defun cmacs-lattice-chat--tell (&rest _)
  "Tell the daemon what is on the screen, for its notifications."
  (when (cmacs-lattice-connected-p)
    (with-current-buffer (window-buffer (selected-window))
      (let* ((active (and (cmacs-lattice-chat--focused-p) t))
             (chat (and active (derived-mode-p 'cmacs-lattice-chat-mode)))
             (now (list active (and chat cmacs-lattice-chat--account)
                        (and chat cmacs-lattice-chat--room))))
        (unless (equal now cmacs-lattice-chat--told)
          (setq cmacs-lattice-chat--told now)
          (when chat (cmacs-lattice-chat--mark-new))
          (cmacs-lattice--write
           `((id . ,(cl-incf cmacs-lattice--next-id))
             (method . "client.state")
             (params . ((active . ,(if active t :false))
                        (focus_account . ,(or (nth 1 now) ""))
                        (focus_room . ,(or (nth 2 now) "")))))))
        (when chat (cmacs-lattice-chat--look))))))

(defun cmacs-lattice-chat--look ()
  "Mark this room read when the user is looking at it."
  (when (and cmacs-lattice-chat--unread
             (cmacs-lattice-connected-p)
             (eq (window-buffer (selected-window)) (current-buffer))
             (cmacs-lattice-chat--focused-p))
    (setq cmacs-lattice-chat--unread nil)
    (cmacs-lattice-request "room.mark_read" (cmacs-lattice-chat--where)
                           #'ignore)))

(defun cmacs-lattice-chat--header ()
  "Return the header line."
  (let ((room (cmacs-lattice-room cmacs-lattice-chat--room
                                  cmacs-lattice-chat--account)))
    (replace-regexp-in-string
     "%" "%%"
     (concat
      " " (if room (cmacs-lattice-room-name room) cmacs-lattice-chat--room)
      (if cmacs-lattice-chat--thread " / thread" "")
      (cond
       ((not (cmacs-lattice-connected-p))
        (concat "  " (cmacs-lattice-status)))
       (cmacs-lattice-chat--editing "  Editing")
       (cmacs-lattice-chat--reply
        (format "  Answering %s"
                (cmacs-lattice-chat--name cmacs-lattice-chat--reply)))
       (cmacs-lattice-chat--typing
        (concat "  " (cmacs-lattice--one-line cmacs-lattice-chat--typing)))
       (cmacs-lattice-chat--unverified
        "  Encrypted, with sessions nobody verified")
       (cmacs-lattice-chat--encrypted "  Encrypted")
       (t "  Not encrypted"))
      (if (cmacs-lattice--get 'tombstoned cmacs-lattice-chat--details)
          "  This room was replaced" "")
      (if-let* ((pinned (cmacs-lattice--get 'pinned
                                            cmacs-lattice-chat--details)))
          (format "  %d pinned" (length pinned)) "")
      ;; this runs while the window is drawn: where it ended before is all
      ;; that may be asked, working it out would draw it again
      (cond ((>= (or (window-end) 0) cmacs-lattice-chat--input)
             (setq cmacs-lattice-chat--below 0)
             "")
            ((> cmacs-lattice-chat--below 0)
             (format "  ▼ %d new below" cmacs-lattice-chat--below))
            (t ""))
      (mapconcat (lambda (banner) (concat "  " banner))
                 (delq nil (let (all)
                             (run-hook-wrapped
                              'cmacs-lattice-chat-banner-functions
                              (lambda (f) (push (funcall f) all) nil))
                             all))
                 "")))))

;;;; Drafts

(defcustom cmacs-lattice-save-drafts t
  "Non-nil means what you did not send is kept when cmacs exits.
It is kept in a file only you can read, as you typed it."
  :type 'boolean :group 'cmacs-lattice)

(defvar cmacs-lattice-chat--drafts 'unread
  "What was written and not sent: (ACCOUNT ROOM THREAD) to text.
`unread' until the file was read.")

(defun cmacs-lattice-chat--draft-file ()
  "Return the name of the file the drafts are kept in."
  (expand-file-name "cmacs/lattice-drafts.eld"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state")))

(defun cmacs-lattice-chat--drafts ()
  "Return the table of drafts, reading the file the first time."
  (when (eq cmacs-lattice-chat--drafts 'unread)
    (setq cmacs-lattice-chat--drafts (make-hash-table :test #'equal))
    (let ((file (cmacs-lattice-chat--draft-file)))
      (when (and cmacs-lattice-save-drafts (not noninteractive)
                 (file-readable-p file))
        (dolist (cell (ignore-errors
                        (with-temp-buffer (insert-file-contents file)
                                          (read (current-buffer)))))
          (when (and (consp cell) (stringp (cdr cell)))
            (puthash (car cell) (cdr cell) cmacs-lattice-chat--drafts))))))
  cmacs-lattice-chat--drafts)

(defun cmacs-lattice-chat--keep-draft ()
  "Keep what is written here; a file in it is not kept."
  (when (and cmacs-lattice-chat--room cmacs-lattice-chat--input
             (null cmacs-lattice-chat--editing))
    (let ((key (list cmacs-lattice-chat--account cmacs-lattice-chat--room
                     cmacs-lattice-chat--thread))
          (text (car (cmacs-lattice-chat--written))))
      (if (string-blank-p text) (remhash key (cmacs-lattice-chat--drafts))
        (puthash key text (cmacs-lattice-chat--drafts))))))

(defun cmacs-lattice-chat--save-drafts ()
  "Write the drafts to their file, or delete it when there are none."
  (dolist (buffer (cmacs-lattice-chat--buffers nil nil))
    (with-current-buffer buffer (cmacs-lattice-chat--keep-draft)))
  ;; a batch run is no session of the user's
  (unless (or noninteractive (eq cmacs-lattice-chat--drafts 'unread))
    (let ((file (cmacs-lattice-chat--draft-file)) (all nil))
      (maphash (lambda (key text) (push (cons key text) all))
               cmacs-lattice-chat--drafts)
      (cond
       ((and all cmacs-lattice-save-drafts)
        (with-file-modes #o700 (make-directory (file-name-directory file) t))
        (with-file-modes #o600
          (with-temp-buffer
            (let ((print-length nil) (print-level nil)) (prin1 all (current-buffer)))
            (write-region nil nil file nil 'quiet)))
        (set-file-modes file #o600))
       ((file-exists-p file) (delete-file file))))))

(add-hook 'kill-emacs-hook #'cmacs-lattice-chat--save-drafts)

;;;; Writing

(defun cmacs-lattice-chat--input-string ()
  "Return what is written at the prompt."
  (buffer-substring-no-properties cmacs-lattice-chat--input (point-max)))

(defun cmacs-lattice-chat--set-input (text)
  "Write TEXT at the prompt instead of what is there."
  (delete-region cmacs-lattice-chat--input (point-max))
  (goto-char (point-max))
  (insert text))

(defun cmacs-lattice-chat--trusted (method plist callback)
  "Ask the daemon METHOD with PLIST from this room; CALLBACK as ever.
When it would go to sessions nobody verified, the user is asked, and it
is asked for again after a yes, for exactly the sessions that were named."
  (let ((buffer (current-buffer)) (where (cmacs-lattice-chat--where)))
    (cmacs-lattice-request
     method (append plist where)
     (lambda (result error)
       (if (not (eql (plist-get error :code) cmacs-lattice--needs-confirmation))
           (funcall callback result error)
         (cmacs-lattice--soon
          (lambda ()
            (let* ((why (plist-get error :message))
                   ;; the key as it is now, before the question: a change
                   ;; while it is open is what the key is there to catch
                   (key (and (buffer-live-p buffer)
                             (equal why (buffer-local-value
                                         'cmacs-lattice-chat--unverified
                                         buffer))
                             (buffer-local-value
                              'cmacs-lattice-chat--unverified-key buffer))))
              (if (not (condition-case nil
                           (yes-or-no-p (concat (cmacs-lattice--one-line why)
                                                "  Send anyway? "))
                         (quit nil)))
                  (funcall callback nil '(:code 0 :message "Not sent"))
                (cmacs-lattice-request
                 "chat.accept_unverified"
                 (append (list :unverified why)
                         (and key (list :unverified_key key)) where)
                 (lambda (_result problem)
                   (if problem (funcall callback nil problem)
                     (if (buffer-live-p buffer)
                         (with-current-buffer buffer
                           (cmacs-lattice-chat--trusted method plist callback))
                       (cmacs-lattice-request
                        method (append plist where) callback))))))))))))))

(defvar cmacs-lattice-chat--scratch nil
  "The private directory of pictures pasted from the clipboard, or nil.")

(defun cmacs-lattice-chat--scratch-directory ()
  "Return a directory only this user can enter, deleted when cmacs exits."
  (unless (and cmacs-lattice-chat--scratch
               (file-directory-p cmacs-lattice-chat--scratch))
    (setq cmacs-lattice-chat--scratch (make-temp-file "cmacs-lattice-" t)))
  cmacs-lattice-chat--scratch)

(defun cmacs-lattice-chat--forget-scratch ()
  "Delete the pictures that were pasted."
  (when (and cmacs-lattice-chat--scratch
             (file-directory-p cmacs-lattice-chat--scratch))
    (delete-directory cmacs-lattice-chat--scratch t))
  (setq cmacs-lattice-chat--scratch nil))

(add-hook 'kill-emacs-hook #'cmacs-lattice-chat--forget-scratch)

(defun cmacs-lattice-chat--chip (path)
  "Return the text that stands for the file PATH."
  (let ((label (format "[%s, %s]"
                       (cmacs-lattice--one-line (file-name-nondirectory path))
                       (file-size-human-readable
                        (file-attribute-size (file-attributes path))))))
    ;; the list is made anew for each chip, so two next to each other
    ;; are two runs of the property
    (propertize label 'face 'cmacs-lattice-file 'rear-nonsticky t
                'help-echo path 'cmacs-lattice-file (list path label))))

(defun cmacs-lattice-chat--chips ()
  "Return the chips at the prompt in order: a list of (START END FILE).
FILE is the path, or nil when a part of the chip was deleted."
  (let ((at (marker-position cmacs-lattice-chat--input)) (chips nil))
    (while (< at (point-max))
      (let ((file (get-text-property at 'cmacs-lattice-file))
            (next (next-single-property-change at 'cmacs-lattice-file nil
                                               (point-max))))
        (when file
          (push (list at next
                      (and (equal (buffer-substring-no-properties at next)
                                  (nth 1 file))
                           (car file)))
                chips))
        (setq at next)))
    (nreverse chips)))

(defun cmacs-lattice-chat--drop-broken (&rest _)
  "Delete what is left of a chip of which a part was deleted."
  (unless undo-in-progress
    (save-excursion
      (dolist (chip (nreverse (cmacs-lattice-chat--chips)))
        (unless (nth 2 chip)
          (delete-region (nth 0 chip) (nth 1 chip)))))))

(defun cmacs-lattice-chat--written ()
  "Return (TEXT . FILES), what is written at the prompt."
  (let ((text nil) (files nil) (at (marker-position
                                    cmacs-lattice-chat--input)))
    (pcase-dolist (`(,start ,end ,file) (cmacs-lattice-chat--chips))
      (push (buffer-substring-no-properties at start) text)
      (when file (push file files))
      (setq at end))
    (push (buffer-substring-no-properties at (point-max)) text)
    (cons (string-trim (apply #'concat (nreverse text)) "[\n]+")
          (nreverse files))))

(defun cmacs-lattice-chat--parts (text files reply edits)
  "Return the messages that TEXT and FILES are, each a plist.
REPLY and EDITS are of the text.  The text is the caption of a file that
is alone, unless it is an answer or a command, which a caption cannot be."
  (if (and files (null (cdr files)) (null reply)
           (not (string-prefix-p "/" text)))
      (list (list :file (car files)
                  :caption (unless (string-blank-p text) text)))
    (append (unless (string-blank-p text)
              (list (list :text text :reply reply :edits edits)))
            (mapcar (lambda (file) (list :file file)) files))))

(defun cmacs-lattice-chat--send (buffer parts)
  "Send PARTS from BUFFER, one after the other so that they stay in order.
What does not go is put back at the prompt."
  (when (and parts (buffer-live-p buffer))
    (with-current-buffer buffer
      (let* ((part (car parts)) (file (plist-get part :file)))
        (cmacs-lattice-chat--trusted
         (if file "chat.attach" "chat.text")
         (if file (list :path file :caption (plist-get part :caption))
           (list :text (plist-get part :text)
                 :reply_to (plist-get part :reply)
                 :edits (plist-get part :edits)))
         (lambda (result error)
           (if error
               (progn (cmacs-lattice-chat--give-back buffer parts)
                      (cmacs-lattice-chat--say nil error))
             (when-let* ((feedback (cmacs-lattice--get 'feedback result)))
               (message "%s" (cmacs-lattice-chat--clean feedback)))
             (cmacs-lattice-chat--send buffer (cdr parts)))))))))

(defun cmacs-lattice-chat--give-back (buffer parts)
  "Put PARTS, which were not sent, back at the prompt of BUFFER.
They go above what was written since."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((since (not (string-empty-p (cmacs-lattice-chat--input-string)))))
        (save-excursion
          (goto-char cmacs-lattice-chat--input)
          (dolist (part parts)
            (when-let* ((text (or (plist-get part :text)
                                  (plist-get part :caption))))
              (insert text "\n"))
            (when-let* ((file (plist-get part :file)))
              (if (file-readable-p file)
                  (insert (cmacs-lattice-chat--chip file) "\n")
                (message "lattice: %s is gone" file))))
          (unless (or since (not (bolp))
                      (= (point) cmacs-lattice-chat--input))
            (delete-char -1)))
        (unless since (goto-char (point-max)))))))

(defvar cmacs-lattice-chat-commands nil
  "Slash commands that open something here: an alist of name to function.
The function is called with what follows the command, a string.  The rest
are the daemon's.")

(defun cmacs-lattice-chat--command (text)
  "Run TEXT if it is a command of this client; return non-nil if so."
  (when (string-match "\\`/\\([a-z]+\\)\\(?:[ \t]+\\(\\(?:.\\|\n\\)*\\)\\)?\\'"
                      text)
    (when-let* ((function (cdr (assoc (match-string 1 text)
                                      cmacs-lattice-chat-commands))))
      (let ((rest (string-trim (or (match-string 2 text) ""))))
        (cmacs-lattice-chat--set-input "")
        (funcall function rest)
        t))))

(defun cmacs-lattice-chat-send ()
  "Send what is written, with its files."
  (interactive)
  (unless (cmacs-lattice-chat--command
           (car (cmacs-lattice-chat--written)))
    (cmacs-lattice-chat--send-written)))

(defun cmacs-lattice-chat--send-written ()
  "Send what is written, which is no command of this client."
  (pcase-let ((`(,text . ,files) (cmacs-lattice-chat--written))
              (reply (cmacs-lattice--get 'event_id
                                         cmacs-lattice-chat--reply))
              (edits (cmacs-lattice--get 'event_id
                                         cmacs-lattice-chat--editing)))
    (when (and (string-blank-p text) (null files))
      (user-error "Nothing to send"))
    (when (and edits files)
      (user-error "An edit cannot carry a file: C-c C-k, then send it"))
    (dolist (file files)
      (unless (file-readable-p file) (user-error "%s is gone" file)))
    (unless (cmacs-lattice-connected-p)
      (user-error "%s" (cmacs-lattice-status)))
    (setq cmacs-lattice-chat--reply nil
          cmacs-lattice-chat--editing nil)
    (cmacs-lattice-chat--set-input "")
    (setq buffer-undo-list nil)
    (cmacs-lattice-chat--stop-typing)
    (force-mode-line-update)
    (cmacs-lattice-chat--send
     (current-buffer) (cmacs-lattice-chat--parts text files reply edits))))

(defun cmacs-lattice-chat-clear ()
  "Clear what is written, and stop answering or editing.
Undo brings the text back."
  (interactive)
  (setq cmacs-lattice-chat--reply nil
        cmacs-lattice-chat--editing nil)
  (undo-boundary)
  (cmacs-lattice-chat--set-input "")
  (undo-boundary)
  (cmacs-lattice-chat--stop-typing)
  (force-mode-line-update))

(defvar cmacs-lattice-chat-open-functions nil
  "Called with an event RET was pressed on, until one opens it.")

(defun cmacs-lattice-chat-return ()
  "Start a new line; on a message, open what it has.
That is the link at point, its thread or its file.  Nothing is sent."
  (interactive)
  (if (>= (point) cmacs-lattice-chat--input)
      (call-interactively #'newline)
    (let ((event (cmacs-lattice-chat--at-point)))
      (cond
       ((get-text-property (point) 'shr-url) (shr-browse-url))
       ((get-text-property (point) 'cmacs-lattice-thread)
        (cmacs-lattice-chat-thread))
       ((run-hook-with-args-until-success
         'cmacs-lattice-chat-open-functions event))
       ((cmacs-lattice--get 'media_mxc event)
        (call-interactively #'cmacs-lattice-chat-save-file))
       (t (message "Nothing to open here"))))))

(defun cmacs-lattice-chat--tell-typing (typing)
  "Tell the server whether the user is TYPING."
  (setq cmacs-lattice-chat--told-typing (and typing (float-time)))
  (cmacs-lattice-request "room.typing"
                         (list :account cmacs-lattice-chat--account
                               :room cmacs-lattice-chat--room
                               :typing (if typing t :false))
                         #'ignore))

(defun cmacs-lattice-chat--stop-typing ()
  "The user stopped typing."
  (when (timerp cmacs-lattice-chat--typing-timer)
    (cancel-timer cmacs-lattice-chat--typing-timer)
    (setq cmacs-lattice-chat--typing-timer nil))
  (when cmacs-lattice-chat--told-typing
    (cmacs-lattice-chat--tell-typing nil)))

(defun cmacs-lattice-chat--typed ()
  "Something was typed: the server is told every few seconds."
  (when (and cmacs-lattice-send-typing (null cmacs-lattice-chat--thread)
             (cmacs-lattice-connected-p)
             (>= (point) cmacs-lattice-chat--input)
             ;; a command is nobody else's business
             (not (eq (char-after cmacs-lattice-chat--input) ?/)))
    (when (or (null cmacs-lattice-chat--told-typing)
              (> (- (float-time) cmacs-lattice-chat--told-typing) 4))
      (cmacs-lattice-chat--tell-typing t))
    (when (timerp cmacs-lattice-chat--typing-timer)
      (cancel-timer cmacs-lattice-chat--typing-timer))
    (setq cmacs-lattice-chat--typing-timer
          (run-at-time 6 nil
                       (lambda (buffer)
                         (when (buffer-live-p buffer)
                           (with-current-buffer buffer
                             (cmacs-lattice-chat--stop-typing))))
                       (current-buffer)))))

(defconst cmacs-lattice-chat--slash
  '("me" "later" "react" "shrug" "plain" "join" "leave" "invite" "kick" "ban"
    "unban" "topic" "nick" "presence" "status" "createroom" "createspace" "dm"
    "notify" "knock" "report" "ignore" "unignore" "delpack" "poll" "vote"
    "endpoll" "location" "game")
  "The slash commands the daemon does.")

(defvar-local cmacs-lattice-chat--emotes nil
  "Custom emoji: an alist of shortcode to image, or `asked'.")

(defun cmacs-lattice-chat--complete ()
  "Complete a member after @, a command after / or an emoji after :."
  (when (>= (point) cmacs-lattice-chat--input)
    (let* ((end (point))
           (start (save-excursion
                    (skip-chars-backward "^ \t\n@:/" cmacs-lattice-chat--input)
                    (and (> (point) cmacs-lattice-chat--input)
                         (1- (point)))))
           (mark (and start (char-after start))))
      (pcase mark
        (?@
         (let ((names (make-hash-table :test #'equal)))
           (dolist (member cmacs-lattice-chat--members)
             (when (equal (cmacs-lattice--get 'membership member) "join")
               (puthash (cmacs-lattice--get 'user_id member)
                        (cmacs-lattice--one-line
                         (cmacs-lattice--get 'display_name member))
                        names)))
           (list start end (hash-table-keys names)
                 :annotation-function
                 (lambda (id) (concat "  " (gethash id names)))
                 :exclusive 'no)))
        ((and ?/ (guard (= start cmacs-lattice-chat--input)))
         (list start end
               (mapcar (lambda (name) (concat "/" name))
                       (append (mapcar #'car cmacs-lattice-chat-commands)
                               (mapcar #'car cmacs-lattice-prefs--commands)
                               cmacs-lattice-chat--slash))
               :exclusive 'no))
        (?:
         (cmacs-lattice-chat--want-emotes)
         (when (consp cmacs-lattice-chat--emotes)
           (list start end
                 (mapcar (lambda (emote) (concat ":" (car emote) ":"))
                         cmacs-lattice-chat--emotes)
                 :exclusive 'no)))))))

(defun cmacs-lattice-chat--packs (result)
  "Return the images of the packs in RESULT.
Each is a plist of :code, :url, :body, :info, :pack and :usage."
  (let (images)
    (dolist (pack (cmacs-lattice--get 'packs result))
      (when-let* ((content (ignore-errors
                             (json-parse-string
                              (cmacs-lattice--get 'content pack)
                              :object-type 'alist :array-type 'list
                              :null-object nil :false-object nil))))
        (let ((about (cmacs-lattice--get 'pack content)))
          (dolist (image (cmacs-lattice--get 'images content))
            (push (list :code (symbol-name (car image))
                        :url (cmacs-lattice--get 'url (cdr image))
                        :body (cmacs-lattice--get 'body (cdr image))
                        :info (cmacs-lattice--get 'info (cdr image))
                        :pack (or (cmacs-lattice--get 'display_name about) "")
                        :usage (or (cmacs-lattice--get 'usage (cdr image))
                                   (cmacs-lattice--get 'usage about)))
                  images)))))
    (nreverse images)))

(defun cmacs-lattice-chat--want-emotes ()
  "Ask for the custom emoji of this room, once."
  (unless cmacs-lattice-chat--emotes
    (setq cmacs-lattice-chat--emotes 'asked)
    (let ((buffer (current-buffer)))
      (cmacs-lattice-request
       "emotes.open" (list :account cmacs-lattice-chat--account
                           :room cmacs-lattice-chat--room)
       (lambda (result _error)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (setq cmacs-lattice-chat--emotes
                   (cl-loop for image in (cmacs-lattice-chat--packs result)
                            for usage = (plist-get image :usage)
                            when (or (null usage) (member "emoticon" usage))
                            collect (cons (plist-get image :code)
                                          image))))))))))

;;;; Commands on a message

(defun cmacs-lattice-chat--at-point ()
  "Return the event at point; at the prompt, the last one."
  (let ((node (ewoc-locate cmacs-lattice-chat--ewoc (point))))
    (unless node (user-error "No message here"))
    (cmacs-lattice-row-event (ewoc-data node))))

(defun cmacs-lattice-chat--sent-at-point ()
  "Like `cmacs-lattice-chat--at-point', for a message the server has."
  (let ((event (cmacs-lattice-chat--at-point)))
    (unless (cmacs-lattice--get 'event_id event)
      (user-error "This message has not been sent yet"))
    event))

(defun cmacs-lattice-chat-reply ()
  "Answer the message at point with the next one."
  (interactive)
  (setq cmacs-lattice-chat--reply (cmacs-lattice-chat--sent-at-point)
        cmacs-lattice-chat--editing nil)
  (goto-char (point-max))
  (force-mode-line-update))

(defun cmacs-lattice-chat-edit ()
  "Edit your message at point; at the prompt, your last one."
  (interactive)
  (let ((event (if (>= (point) cmacs-lattice-chat--input)
                   (let ((node (ewoc-nth cmacs-lattice-chat--ewoc -1)))
                     (while (and node
                                 (let ((e (cmacs-lattice-row-event
                                           (ewoc-data node))))
                                   (not (and (cmacs-lattice-chat--own-p e)
                                             (equal (cmacs-lattice-chat--kind e) "text")
                                             (cmacs-lattice--get
                                              'event_id e)))))
                       (setq node (ewoc-prev cmacs-lattice-chat--ewoc node)))
                     (and node (cmacs-lattice-row-event (ewoc-data node))))
                 (cmacs-lattice-chat--sent-at-point))))
    (unless (and event (cmacs-lattice-chat--own-p event)
                 (equal (cmacs-lattice-chat--kind event) "text"))
      (user-error "Only your own text can be edited"))
    (setq cmacs-lattice-chat--editing event
          cmacs-lattice-chat--reply nil)
    (cmacs-lattice-chat--set-input
     (or (cmacs-lattice--get 'body (cmacs-lattice-chat--latest event)) ""))
    (force-mode-line-update)))

(defun cmacs-lattice-chat-react (key)
  "React to the message at point with KEY, or take that back."
  (interactive
   (progn (cmacs-lattice-chat--sent-at-point)
          (list (completing-read "React with: "
                                 '("👍" "❤️" "😂" "🎉" "👀" "👎")))))
  (cmacs-lattice-request
   "chat.react"
   (cmacs-lattice-chat--where
    :event_id (cmacs-lattice--get 'event_id
                                  (cmacs-lattice-chat--sent-at-point))
    :key key)))

(defun cmacs-lattice-chat-delete (&optional reason)
  "Delete the message at point for everybody.
With a prefix argument, ask for a REASON to tell them."
  (interactive (list (and current-prefix-arg (read-string "Because: "))))
  (let ((event (cmacs-lattice-chat--sent-at-point)))
    (when (yes-or-no-p
           (format "Delete \"%s\" for everybody? "
                   (truncate-string-to-width
                    (cmacs-lattice--one-line
                     (cmacs-lattice--get 'body event))
                    40 nil nil "…")))
      (cmacs-lattice-request
       "chat.redact"
       (cmacs-lattice-chat--where
        :event_id (cmacs-lattice--get 'event_id event) :reason reason)))))

(defun cmacs-lattice-chat-retry ()
  "Send the message at point, which failed, again."
  (interactive)
  (let ((row (ewoc-data (or (ewoc-locate cmacs-lattice-chat--ewoc (point))
                            (user-error "No message here")))))
    (unless (equal (cmacs-lattice-row-state row) "failed")
      (user-error "This message did not fail"))
    (cmacs-lattice-chat--trusted
     "chat.retry" (list :txn_id (cmacs-lattice--get
                                 'txn_id (cmacs-lattice-row-event row)))
     #'cmacs-lattice-chat--say)))

(defun cmacs-lattice-chat-first-unread ()
  "Go to the first message that was new when you came here."
  (interactive)
  (if-let* ((node (gethash cmacs-lattice-chat--marker
                           cmacs-lattice-chat--ids)))
      (goto-char (ewoc-location (or (ewoc-next cmacs-lattice-chat--ewoc node)
                                    node)))
    (user-error "Nothing new, or it is further back: M-x \
cmacs-lattice-chat-older")))

(defun cmacs-lattice-chat-latest ()
  "Go to the newest message, and the prompt."
  (interactive)
  (goto-char (point-max))
  (setq cmacs-lattice-chat--below 0)
  (force-mode-line-update))

(defun cmacs-lattice-chat-reply-last ()
  "Answer the newest message of somebody else."
  (interactive)
  (let ((node (ewoc-nth cmacs-lattice-chat--ewoc -1)))
    (while (and node
                (let ((event (cmacs-lattice-row-event (ewoc-data node))))
                  (or (cmacs-lattice-chat--own-p event)
                      (cmacs-lattice-chat--redacted-p event)
                      (member (cmacs-lattice-chat--kind event)
                              '("state" "call" "security-warning")))))
      (setq node (ewoc-prev cmacs-lattice-chat--ewoc node)))
    (unless node (user-error "Nothing to answer"))
    (goto-char (ewoc-location node))
    (cmacs-lattice-chat-reply)))

;;;; Putting files into a message

(defun cmacs-lattice-chat--check-file (file)
  "Return the absolute name of FILE, or signal why it cannot be sent."
  (let* ((path (expand-file-name file))
         (limit (cmacs-lattice--get
                 'upload_limit (cdr (assoc cmacs-lattice-chat--account
                                           cmacs-lattice--accounts))))
         (size (and (not (file-remote-p path))
                    (file-attribute-size (file-attributes path)))))
    (cond
     ((file-remote-p path) (user-error "The daemon cannot read a remote file"))
     ((not (file-regular-p path)) (user-error "%s is no file" path))
     ((not (file-readable-p path)) (user-error "%s cannot be read" path))
     ((and limit (> limit 0) (> size limit))
      (user-error "%s is %s, and the server takes %s"
                  (file-name-nondirectory path)
                  (file-size-human-readable size)
                  (file-size-human-readable limit))))
    path))

(defun cmacs-lattice-chat--insert-files (files)
  "Put FILES into the message, at point or, on a message, at the end."
  (let ((chips (mapcar (lambda (file)
                         (cmacs-lattice-chat--chip
                          (cmacs-lattice-chat--check-file file)))
                       files)))
    (when (< (point) cmacs-lattice-chat--input) (goto-char (point-max)))
    (dolist (chip chips)
      (unless (or (= (point) cmacs-lattice-chat--input)
                  (memq (char-before) '(?\s ?\n)))
        (insert " "))
      (insert chip " "))))

(defun cmacs-lattice-chat-attach (file)
  "Put FILE into the message; with a wildcard, every file it matches."
  (interactive (list (read-file-name "Insert file: " nil nil 'confirm)))
  (cmacs-lattice-chat--insert-files
   (if (file-exists-p file) (list file)
     (or (cl-remove-if-not #'file-regular-p
                           (file-expand-wildcards (expand-file-name file) t))
         (user-error "%s is no file" file)))))

(defun cmacs-lattice-chat-insert-text (file)
  "Put the text of FILE into the message, as a block of code."
  (interactive (list (read-file-name "Insert the text of: " nil nil t)))
  (let ((path (cmacs-lattice-chat--check-file file)))
    (when (> (file-attribute-size (file-attributes path)) 30000)
      (user-error "Too long for a message; insert the file itself"))
    (cmacs-lattice-chat--insert-code
     (with-temp-buffer (insert-file-contents path) (buffer-string))
     (or (file-name-extension path) ""))))

(defun cmacs-lattice-chat--insert-code (text language)
  "Put TEXT, which is LANGUAGE, into the message as a block of code."
  (when (< (point) cmacs-lattice-chat--input) (goto-char (point-max)))
  (unless (bolp) (insert "\n"))
  ;; longer than any run of backquotes in the text
  (let ((fence "```"))
    (while (string-search fence text) (setq fence (concat fence "`")))
    (insert fence language "\n" (string-trim-right text "[\n]+") "\n"
            fence "\n")))

(defun cmacs-lattice-chat-insert-emoji ()
  "Put an emoji into the message."
  (interactive)
  (when (< (point) cmacs-lattice-chat--input) (goto-char (point-max)))
  (call-interactively (if (fboundp 'cmacs-emoji-insert) #'cmacs-emoji-insert
                        #'emoji-search)))

(defun cmacs-lattice-chat--insert-picture (type data)
  "Put DATA, a picture of TYPE from the clipboard, into the message."
  (let ((file (expand-file-name
               (format-time-string
                (concat "picture-%Y%m%d-%H%M%S-%3N."
                        (pcase (symbol-name type)
                          ("image/jpeg" "jpg") ("image/gif" "gif")
                          ("image/webp" "webp") (_ "png"))))
               (cmacs-lattice-chat--scratch-directory)))
        (coding-system-for-write 'binary))
    (with-file-modes #o600 (write-region data nil file nil 'quiet))
    (cmacs-lattice-chat--insert-files (list file))))

(defun cmacs-lattice-chat--uris (text)
  "Return the files that TEXT, a list of file: addresses, names."
  (delq nil (mapcar (lambda (line)
                      (and (string-prefix-p "file:" line)
                           (dnd-get-local-file-name line t)))
                    (split-string (or text "") "[\r\n\0]+" t))))

(defun cmacs-lattice-chat-paste ()
  "Paste: copied files and a copied picture go into the message as files."
  (interactive)
  (let* ((clip (lambda (type)
                 (and (display-graphic-p)
                      (ignore-errors (gui-get-selection 'CLIPBOARD type)))))
         (targets (append (funcall clip 'TARGETS) nil))
         (files (and (memq 'text/uri-list targets)
                     (cmacs-lattice-chat--uris
                      (funcall clip 'text/uri-list))))
         (type (cl-find-if (lambda (type) (memq type targets))
                           '(image/png image/jpeg image/webp image/gif)))
         (data (and type (null files) (funcall clip type))))
    (when (< (point) cmacs-lattice-chat--input) (goto-char (point-max)))
    (cond (files (cmacs-lattice-chat--insert-files files))
          ((and data (not (string-empty-p data)))
           (cmacs-lattice-chat--insert-picture type data))
          (t (yank)))))

(defun cmacs-lattice-chat--dropped (uri _action)
  "Put the file URI, dropped on the window, into the message."
  (cmacs-lattice-chat--insert-files
   (list (or (dnd-get-local-file-name uri t)
             (user-error "%s is no file" uri))))
  'private)

;;;###autoload
(defun cmacs-lattice-share (room)
  "Put what is here into a message to ROOM, which you then send.
In Dired that is the marked files; with an active region, its text as a
block of code; otherwise the file of this buffer."
  (interactive
   (progn
     (cmacs-lattice--ensure)
     (let ((choices (cmacs-lattice--room-choices)))
       (unless choices (user-error "%s" (cmacs-lattice-status)))
       (list (cdr (assoc (completing-read "Share in: " choices nil t)
                         choices))))))
  (let* ((files (and (derived-mode-p 'dired-mode)
                     (fboundp 'dired-get-marked-files)
                     (dired-get-marked-files)))
         (text (and (null files) (use-region-p)
                    (buffer-substring-no-properties (region-beginning)
                                                    (region-end))))
         (language (string-remove-suffix
                    "-mode" (string-remove-suffix
                             "-ts-mode" (symbol-name major-mode))))
         (file (and (null files) (null text) buffer-file-name)))
    (unless (or files text file)
      (user-error "No marked files, region or file here"))
    (cmacs-lattice-open-room room)
    (if text (cmacs-lattice-chat--insert-code text language)
      (cmacs-lattice-chat--insert-files (or files (list file))))))

(defun cmacs-lattice-chat-thread ()
  "Open the thread of the message at point, or start one."
  (interactive)
  (when cmacs-lattice-chat--thread (user-error "This is a thread"))
  (cmacs-lattice-open-room
   cmacs-lattice-chat--room cmacs-lattice-chat--account
   (cmacs-lattice--get 'event_id (cmacs-lattice-chat--sent-at-point))))

(defun cmacs-lattice-chat-older ()
  "Load older messages."
  (interactive)
  (cond
   (cmacs-lattice-chat--loading (message "Still loading"))
   ((not cmacs-lattice-chat--older) (message "This is the beginning"))
   (t
    (setq cmacs-lattice-chat--loading t)
    (let ((buffer (current-buffer)))
      (cmacs-lattice-request
       "timeline.load_older" (cmacs-lattice-chat--where :limit 50)
       (lambda (_result error)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (setq cmacs-lattice-chat--loading nil)))
         (cmacs-lattice-chat--say nil error)))))))

(defun cmacs-lattice-chat--scrolled (window start)
  "Load older messages when WINDOW, from START, shows the first one."
  (with-current-buffer (window-buffer window)
    (when (and (<= start (+ (point-min) 1))
               cmacs-lattice-chat--older
               (not cmacs-lattice-chat--loading)
               (cmacs-lattice-connected-p)
               (eq window (selected-window)))
      (cmacs-lattice--soon
       (lambda (buffer)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (and cmacs-lattice-chat--older
                        (not cmacs-lattice-chat--loading))
               (cmacs-lattice-chat-older)))))
       (current-buffer)))))

(defun cmacs-lattice-chat-previous ()
  "Go to the message above."
  (interactive)
  (ewoc-goto-prev cmacs-lattice-chat--ewoc 1))

(defun cmacs-lattice-chat-next ()
  "Go to the message below, and from the last one to the prompt."
  (interactive)
  (unless (and (< (point) cmacs-lattice-chat--input)
               (ewoc-next cmacs-lattice-chat--ewoc
                          (ewoc-locate cmacs-lattice-chat--ewoc))
               (ewoc-goto-next cmacs-lattice-chat--ewoc 1))
    (goto-char (point-max))))

;;;; The mode

(defvar-keymap cmacs-lattice-chat-insert-map
  :doc "What can be put into a message."
  "f" #'cmacs-lattice-chat-attach
  "t" #'cmacs-lattice-chat-insert-text
  "p" #'cmacs-lattice-chat-paste
  "e" #'cmacs-lattice-chat-insert-emoji
  "s" 'cmacs-lattice-chat-sticker
  "v" 'cmacs-lattice-chat-voice
  "o" 'cmacs-lattice-chat-poll
  "l" 'cmacs-lattice-chat-location)

(defvar-keymap cmacs-lattice-chat-mode-map
  :doc "Keys of a Matrix room."
  "RET" #'cmacs-lattice-chat-return
  "M-p" #'cmacs-lattice-chat-previous
  "M-n" #'cmacs-lattice-chat-next
  "TAB" #'completion-at-point
  "C-c C-c" #'cmacs-lattice-chat-send
  "C-c C-k" #'cmacs-lattice-chat-clear
  "C-c C-a" #'cmacs-lattice-chat-attach
  "C-c C-y" #'cmacs-lattice-chat-paste
  "C-c TAB" cmacs-lattice-chat-insert-map
  "C-c C-r" #'cmacs-lattice-chat-reply
  "C-c C-e" #'cmacs-lattice-chat-edit
  "C-c C-d" #'cmacs-lattice-chat-delete
  "C-c C-l" #'cmacs-lattice-chat-react
  "C-c C-t" #'cmacs-lattice-chat-thread
  "C-c C-o" #'cmacs-lattice-chat-older
  "C-c C-s" #'cmacs-lattice-chat-save-file
  "C-c C-f" #'cmacs-lattice-find-room
  "C-c C-b" #'cmacs-lattice
  "C-c C-v" 'cmacs-lattice-chat-play
  "C-c C-w" 'cmacs-lattice-chat-forward
  "C-c C-p" 'cmacs-lattice-chat-pin
  "C-c /" 'cmacs-lattice-search
  "C-c ?" 'cmacs-lattice-menu-chat)

(define-derived-mode cmacs-lattice-chat-mode nil "Lattice-Chat"
  "A Matrix room: the messages, and a prompt below them."
  (setq-local header-line-format '(:eval (cmacs-lattice-chat--header))
              cmacs-lattice-chat--images (make-hash-table :test #'equal)
              completion-at-point-functions '(cmacs-lattice-chat--complete)
              revert-buffer-function
              (lambda (&rest _) (cmacs-lattice-chat--open)))
  (visual-line-mode 1)
  (let ((inhibit-read-only t))
    (erase-buffer)
    (setq cmacs-lattice-chat--ewoc
          (ewoc-create #'cmacs-lattice-chat--draw nil nil t))
    (goto-char (point-max))
    (insert (propertize
             (substitute-command-keys
              "\n── \\<cmacs-lattice-chat-mode-map>\\[cmacs-lattice-chat-send] \
sends, \\[cmacs-lattice-chat-clear] clears, \\[cmacs-lattice-chat-attach] \
adds a file ──\n")
             'face 'cmacs-lattice-prompt
             'read-only "The line above what you write"
             'front-sticky '(read-only) 'rear-nonsticky t)))
  (setq cmacs-lattice-chat--input (point-max-marker))
  (cmacs-lattice-chat--clear)
  (setq buffer-undo-list nil)
  (setq-local dnd-protocol-alist
              (cons '("^file:" . cmacs-lattice-chat--dropped)
                    dnd-protocol-alist))
  ;; Doom hides buffers without a file from its buffer lists
  (when (fboundp 'doom-mark-buffer-as-real-h) (doom-mark-buffer-as-real-h))
  (add-hook 'after-change-functions #'cmacs-lattice-chat--drop-broken nil t)
  (add-hook 'post-self-insert-hook #'cmacs-lattice-chat--typed nil t)
  (add-hook 'kill-buffer-hook #'cmacs-lattice-chat--keep-draft nil t)
  (add-hook 'window-scroll-functions #'cmacs-lattice-chat--scrolled nil t))

;;;; Evil and Doom

;; The messages are read-only, so the keys that change text mean nothing
;; there and are commands on the message at point; below them, in what
;; you write, every key is Evil's own.  Movement is Evil's everywhere,
;; and s, f and t are left to evil-snipe.

(declare-function evil-insert-state "evil-states" (&optional arg))
(declare-function evil-define-key* "evil-core"
                  (state keymap key def &rest bindings))

(defun cmacs-lattice-chat-write ()
  "Go to what you write, in insert state."
  (interactive)
  (goto-char (point-max))
  (when (fboundp 'evil-insert-state) (evil-insert-state)))

(defun cmacs-lattice-chat--on-message (command)
  "Return a binding that is COMMAND on a message, and not there below."
  `(menu-item "" ,command
              :filter ,(lambda (command)
                         (and (< (point) cmacs-lattice-chat--input)
                              command))))

(defun cmacs-lattice-chat--evil-delete (function beg end &optional type
                                                 &rest args)
  "Call FUNCTION, `evil-delete', on BEG, END, TYPE and ARGS.
Deleting the last line of a buffer takes the newline before it as well,
which for the first line of a message is not the user's."
  (if (and (derived-mode-p 'cmacs-lattice-chat-mode)
           (eq type 'line)
           (>= beg cmacs-lattice-chat--input))
      (save-restriction
        (narrow-to-region cmacs-lattice-chat--input (point-max))
        (apply function beg end type args))
    (apply function beg end type args)))

(defun cmacs-lattice-chat--evil ()
  "Bind the keys for Evil."
  (when (fboundp 'evil-define-key*)
    (dolist (binding '(("i" . cmacs-lattice-chat-write)
                       ("I" . cmacs-lattice-chat-write)
                       ("a" . cmacs-lattice-chat-write)
                       ("A" . cmacs-lattice-chat-write)
                       ("o" . cmacs-lattice-chat-write)
                       ("O" . cmacs-lattice-chat-write)
                       ("r" . cmacs-lattice-chat-reply)
                       ("c" . cmacs-lattice-chat-edit)
                       ("D" . cmacs-lattice-chat-delete)
                       ("R" . cmacs-lattice-chat-react)
                       ("P" . cmacs-lattice-chat-pin)
                       ("X" . cmacs-lattice-chat-forward)
                       ("q" . quit-window)
                       ("RET" . cmacs-lattice-chat-return)))
      (evil-define-key* 'normal cmacs-lattice-chat-mode-map
                        (kbd (car binding))
                        (cmacs-lattice-chat--on-message (cdr binding))))
    (evil-define-key* 'normal cmacs-lattice-chat-mode-map
                      (kbd "]]") #'cmacs-lattice-chat-next
                      (kbd "[[") #'cmacs-lattice-chat-previous
                      (kbd "C-j") #'cmacs-lattice-chat-next
                      (kbd "C-k") #'cmacs-lattice-chat-previous
                      (kbd "gr") #'revert-buffer
                      (kbd "]u") #'cmacs-lattice-chat-first-unread
                      (kbd "[u") #'cmacs-lattice-chat-first-unread
                      (kbd "]p") 'cmacs-lattice-pinned
                      (kbd "g?") 'cmacs-lattice-menu-chat
                      (kbd "gp") 'cmacs-lattice-chat-play
                      (kbd "ZZ") #'cmacs-lattice-chat-send
                      (kbd "ZQ") #'cmacs-lattice-chat-clear)
    (advice-add 'evil-delete :around #'cmacs-lattice-chat--evil-delete)))

(with-eval-after-load 'evil (cmacs-lattice-chat--evil))

(add-hook 'cmacs-lattice-event-functions #'cmacs-lattice-chat--on-event)
(add-hook 'cmacs-lattice-changed-functions #'cmacs-lattice-chat--changed)
(add-hook 'window-selection-change-functions #'cmacs-lattice-chat--tell)
(add-hook 'window-buffer-change-functions #'cmacs-lattice-chat--tell)
(add-function :after after-focus-change-function #'cmacs-lattice-chat--tell)

(defun cmacs-lattice-open-room (room &optional account thread)
  "Show ROOM, an id, of ACCOUNT, or its THREAD, the id of a message."
  (let* ((account (or account (cmacs-lattice-account)))
         (buffer (cl-find-if
                  (lambda (buffer)
                    (equal thread (buffer-local-value
                                   'cmacs-lattice-chat--thread buffer)))
                  (cmacs-lattice-chat--buffers account room))))
    (unless buffer
      (setq buffer (generate-new-buffer
                    (format "*lattice: %s%s*"
                            (cmacs-lattice-room-name
                             (or (cmacs-lattice-room room account)
                                 `((room_id . ,room))))
                            (if thread " / thread" ""))))
      (with-current-buffer buffer
        (cmacs-lattice-chat-mode)
        (setq cmacs-lattice-chat--account account
              cmacs-lattice-chat--room room
              cmacs-lattice-chat--thread thread)
        (when-let* ((draft (gethash (list account room thread)
                                    (cmacs-lattice-chat--drafts))))
          (cmacs-lattice-chat--set-input draft))
        (cmacs-lattice-chat--open)))
    (pop-to-buffer-same-window buffer)
    (goto-char (point-max))
    (cmacs-lattice-request "room.shown" (list :account account :room room)
                           #'ignore)
    buffer))

(provide 'cmacs-lattice-chat)
;;; cmacs-lattice-chat.el ends here
