;;; cmacs-lattice-rooms.el --- The Matrix rooms -*- lexical-binding: t; -*-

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

;; The room list: one line a room, in the groups lattice uses, the last
;; active first.  RET opens one.

;;; Code:

(require 'cmacs-lattice)
(require 'cmacs-evil)

(declare-function cmacs-lattice-smart-folder "cmacs-lattice-board" (id))
(declare-function cmacs-lattice-open-room "cmacs-lattice-chat"
                  (room &optional account thread))

(defface cmacs-lattice-group '((t :inherit magit-section-heading
                                  :weight bold))
  "The heading of a group of rooms." :group 'cmacs-lattice)
(defface cmacs-lattice-unread '((t :weight bold))
  "A room with something unread." :group 'cmacs-lattice)
(defface cmacs-lattice-mention '((t :inherit error :weight bold))
  "A count with a mention in it." :group 'cmacs-lattice)
(defface cmacs-lattice-dim '((t :inherit shadow))
  "Times, previews and other small print." :group 'cmacs-lattice)

(defface cmacs-lattice-online '((t :inherit success))
  "Somebody who is here." :group 'cmacs-lattice)

(defcustom cmacs-lattice-show-avatars t
  "Non-nil means the pictures of people and rooms are shown."
  :type 'boolean :group 'cmacs-lattice)

(defconst cmacs-lattice-rooms--buffer "*lattice*")
(defvar cmacs-lattice-rooms--timer nil)
(defvar cmacs-lattice-rooms--space nil
  "The id of the space whose rooms are shown, or nil for every room.")

;;;; Pictures of people and rooms

(defvar cmacs-lattice--avatars (make-hash-table :test #'equal)
  "(MXC . SIZE) to an image, or to `asked'.")
(defvar cmacs-lattice-avatar-functions nil
  "Called with the address of a picture that came.")
(declare-function cmacs-lattice--fetch "cmacs-lattice-chat"
                  (account mxc width callback))
(defvar cmacs-lattice-chat--image-types)

(defun cmacs-lattice--avatar (mxc account)
  "Return the picture MXC as text that shows it, or \"\".
It is asked for as ACCOUNT, and `cmacs-lattice-avatar-functions' run
when it is there."
  (if (not (and mxc cmacs-lattice-show-avatars (display-graphic-p)
                (string-prefix-p "mxc://" mxc)))
      ""
    (let* ((size (frame-char-height)) (key (cons mxc size))
           (image (gethash key cmacs-lattice--avatars)))
      (cond
       ((consp image) (concat (propertize "@" 'display image) " "))
       (image "")
       (t
        (puthash key 'asked cmacs-lattice--avatars)
        (require 'cmacs-lattice-chat)
        (cmacs-lattice--fetch
         account mxc (* 2 size)
         (lambda (data type)
           (when-let* ((data)
                       (kind (cdr (assoc type
                                         cmacs-lattice-chat--image-types)))
                       ((image-type-available-p kind)))
             (puthash key (create-image data kind t :height size
                                        :max-width (* 2 size)
                                        :ascent 'center)
                      cmacs-lattice--avatars)
             (run-hook-with-args 'cmacs-lattice-avatar-functions mxc))))
        "")))))

;;;; Groups

(defconst cmacs-lattice-rooms--known-groups
  '(("invites" . "Invitations") ("m.favourite" . "Favourites")
    ("people" . "People") ("rooms" . "Rooms")
    ("m.lowpriority" . "Low priority"))
  "The groups every account has: id to name.")

(defun cmacs-lattice-rooms--group-name (id)
  "Return the name of the group ID."
  (or (cdr (assoc id cmacs-lattice-rooms--known-groups))
      (if (string-prefix-p "u." id) (substring id 2) id)))

(defun cmacs-lattice-rooms--own-group-p (id)
  "Return non-nil when the group ID is one the user made."
  (string-prefix-p "u." id))

(defun cmacs-lattice-rooms--groups ()
  "Return the ids of the groups there are, in order."
  (let* ((order (cadr (assoc (cmacs-lattice-account) cmacs-lattice--groups)))
         (ids (copy-sequence order)))
    ;; a group exists while a room has its tag
    (dolist (room (cmacs-lattice-rooms-of (cmacs-lattice-account)))
      (dolist (tag (cmacs-lattice--get 'tags room))
        (when (and (cmacs-lattice-rooms--own-group-p tag)
                   (not (member tag ids)))
          (push tag ids))))
    (dolist (known (mapcar #'car (cdr cmacs-lattice-rooms--known-groups)))
      (unless (member known ids) (setq ids (append ids (list known)))))
    (cons "invites" (delete "invites" ids))))

(defun cmacs-lattice-rooms--group (room &optional groups)
  "Return the id of the group of ROOM, the first of GROUPS it is in."
  (let ((flags (cmacs-lattice--get 'flags room))
        (tags (cmacs-lattice--get 'tags room)))
    (cond ((member "invite" flags) "invites")
          ((cl-find-if (lambda (id)
                         (and (not (member id '("people" "rooms" "invites")))
                              (member id tags)))
                       (or groups (cmacs-lattice-rooms--groups))))
          ((member "favourite" flags) "m.favourite")
          ((member "low-priority" flags) "m.lowpriority")
          ((member "dm" flags) "people")
          (t "rooms"))))

(defun cmacs-lattice-rooms--folded ()
  "Return the ids of the groups that are folded."
  (cddr (assoc (cmacs-lattice-account) cmacs-lattice--groups)))

(defun cmacs-lattice-rooms--set-groups (order folded)
  "Keep ORDER and FOLDED, lists of group ids; nil leaves one as it is.
FOLDED may be t, for none."
  (let* ((account (cmacs-lattice-account))
         (cell (or (assoc account cmacs-lattice--groups)
                   (car (push (cons account (cons nil nil))
                              cmacs-lattice--groups)))))
    (when order (setcar (cdr cell) order))
    (when folded (setcdr (cdr cell) (if (eq folded t) nil folded)))
    (cmacs-lattice-request
     "rooms.groups"
     (list :account account :order (and order (vconcat order))
           :collapsed (and folded (if (eq folded t) [] (vconcat folded)))))
    (cmacs-lattice-rooms--draw)))

(defun cmacs-lattice-rooms--tag (room tag add)
  "Give ROOM, an id, TAG, or take it back unless ADD."
  (cmacs-lattice-request "room.tag"
                         (list :account (cmacs-lattice-account) :room room
                               :tag tag :add (if add t :false))))

(defun cmacs-lattice-rooms--read-group (prompt &optional new)
  "Ask with PROMPT for a group and return its id; NEW ones may be named."
  (let* ((choices (mapcar (lambda (id)
                            (cons (cmacs-lattice-rooms--group-name id) id))
                          (remove "invites" (cmacs-lattice-rooms--groups))))
         (name (string-trim (completing-read prompt choices nil (not new)))))
    (when (string-empty-p name) (user-error "A group needs a name"))
    (or (cdr (assoc-string name choices t)) (concat "u." name))))

(defun cmacs-lattice-rooms-move (group &optional room)
  "Move ROOM, by default the one here, to GROUP, an id.
A new name makes the group; \"People\" or \"Rooms\" take it out of one."
  (interactive (list (cmacs-lattice-rooms--read-group "Move to group: " t)))
  (let ((id (or room (cmacs-lattice--room-here))))
    (dolist (tag (cmacs-lattice--get 'tags (cmacs-lattice-room id)))
      (when (and (not (equal tag group))
                 (or (cmacs-lattice-rooms--own-group-p tag)
                     (member tag '("m.favourite" "m.lowpriority"))))
        (cmacs-lattice-rooms--tag id tag nil)))
    (unless (member group '("people" "rooms"))
      (cmacs-lattice-rooms--tag id group t))
    (message "Moved to %s" (cmacs-lattice-rooms--group-name group))))

(defun cmacs-lattice-rooms--shift (group by)
  "Move GROUP, an id, BY places, -1 for up."
  (let* ((order (remove "invites" (cmacs-lattice-rooms--groups)))
         (at (cl-position group order :test #'equal)))
    (when (and at (< -1 (+ at by) (length order)))
      (let ((rest (remove group order)))
        (cmacs-lattice-rooms--set-groups
         (append (take (+ at by) rest) (list group) (nthcdr (+ at by) rest))
         nil)))))

(defun cmacs-lattice-rooms--in-group (group)
  "Return the ids of the rooms with the tag GROUP."
  (cl-loop for room in (cmacs-lattice-rooms-of (cmacs-lattice-account))
           when (member group (cmacs-lattice--get 'tags room))
           collect (cmacs-lattice--get 'room_id room)))

(defun cmacs-lattice-rooms-rename-group (group name)
  "Call GROUP, one of the user's own, NAME."
  (interactive
   (let ((group (cmacs-lattice-rooms--read-group "Rename: ")))
     (list group (read-string "To: "
                              (cmacs-lattice-rooms--group-name group)))))
  (unless (cmacs-lattice-rooms--own-group-p group)
    (user-error "Only a group you made can be renamed"))
  (when (string-blank-p name) (user-error "A group needs a name"))
  (let ((new (concat "u." (string-trim name))))
    (dolist (room (cmacs-lattice-rooms--in-group group))
      (cmacs-lattice-rooms--tag room new t)
      (cmacs-lattice-rooms--tag room group nil))
    (cmacs-lattice-rooms--set-groups
     (cl-substitute new group (remove "invites" (cmacs-lattice-rooms--groups))
                    :test #'equal)
     nil)))

(defun cmacs-lattice-rooms-delete-group (group)
  "Take every room out of GROUP, one of the user's own; leave no room."
  (interactive (list (cmacs-lattice-rooms--read-group "Delete group: ")))
  (unless (cmacs-lattice-rooms--own-group-p group)
    (user-error "Only a group you made can be deleted"))
  (let ((rooms (cmacs-lattice-rooms--in-group group)))
    (when (yes-or-no-p (format "Delete the group %s?  Its %d rooms stay. "
                               (cmacs-lattice-rooms--group-name group)
                               (length rooms)))
      (dolist (room rooms) (cmacs-lattice-rooms--tag room group nil))
      (cmacs-lattice-rooms--set-groups
       (cl-set-difference (cmacs-lattice-rooms--groups)
                          (list group "invites") :test #'equal)
       nil))))

(defun cmacs-lattice-rooms-group-menu ()
  "Do something with the group at point."
  (interactive)
  (let ((group (or (get-text-property (point) 'cmacs-lattice-group)
                   (cmacs-lattice-rooms--read-group "Group: "))))
    (let ((choice
           (completing-read
            (format "%s: " (cmacs-lattice-rooms--group-name group))
            (append '("fold or unfold" "move up" "move down")
                    (and (cmacs-lattice-rooms--own-group-p group)
                         '("rename" "delete")))
            nil t)))
      (pcase choice
        ("fold or unfold" (cmacs-lattice-rooms--fold group))
        ("move up" (cmacs-lattice-rooms--shift group -1))
        ("move down" (cmacs-lattice-rooms--shift group 1))
        ("rename" (cmacs-lattice-rooms-rename-group
                   group (read-string "To: " (cmacs-lattice-rooms--group-name
                                              group))))
        ("delete" (cmacs-lattice-rooms-delete-group group))))))

(defun cmacs-lattice-rooms--fold (group)
  "Fold GROUP, or unfold it."
  (let ((folded (cmacs-lattice-rooms--folded)))
    (cmacs-lattice-rooms--set-groups
     nil (if (member group folded) (or (remove group folded) t)
           (cons group folded)))))

;;;; Spaces

(defun cmacs-lattice-rooms-space (space)
  "Show the rooms of SPACE, an id, only; of every space when nil."
  (interactive
   (let ((spaces (cl-loop
                  for room in (cmacs-lattice-rooms-of (cmacs-lattice-account))
                  when (member "space" (cmacs-lattice--get 'flags room))
                  collect (cons (cmacs-lattice-room-name room)
                                (cmacs-lattice--get 'room_id room)))))
     (list (cdr (assoc (completing-read "Rooms of: "
                                        (cons "Every room" (mapcar #'car
                                                                   spaces))
                                        nil t)
                       spaces)))))
  (setq cmacs-lattice-rooms--space space)
  (cmacs-lattice-rooms--draw))

(defun cmacs-lattice-rooms--shown ()
  "Return the rooms that are listed."
  (cl-remove-if-not
   (lambda (room)
     (let ((flags (cmacs-lattice--get 'flags room)))
       (and (not (member "smart-folder" flags))
            (or (not (member "space" flags)) (member "invite" flags))
            (or (null cmacs-lattice-rooms--space)
                (member cmacs-lattice-rooms--space
                        (cmacs-lattice--get 'spaces room))))))
   (cmacs-lattice-rooms-of (cmacs-lattice-account))))

(defun cmacs-lattice-mark-all-read ()
  "Mark every room that is listed read."
  (interactive)
  (let ((rooms (cl-remove-if-not #'cmacs-lattice-rooms--unread-p
                                 (cmacs-lattice-rooms--shown))))
    (dolist (room rooms)
      (cmacs-lattice-request "room.mark_read"
                             (list :account (cmacs-lattice-account)
                                   :room (cmacs-lattice--get 'room_id room))))
    (message "Marked %d rooms read" (length rooms))))

(defun cmacs-lattice-rooms--unread-p (room)
  "Return non-nil when ROOM has something unread."
  (> (+ (or (cmacs-lattice--get 'unread_count room) 0)
        (or (cmacs-lattice--get 'highlight_count room) 0))
     0))

;;;; Drawing

(defun cmacs-lattice-rooms--time (ms)
  "Return MS, a time in milliseconds, in at most six columns."
  (if (or (null ms) (<= ms 0)) ""
    (let ((time (seconds-to-time (/ ms 1000.0))))
      (format-time-string
       (cond ((equal (format-time-string "%F" time)
                     (format-time-string "%F"))
              "%H:%M")
             ((equal (format-time-string "%Y" time)
                     (format-time-string "%Y"))
              "%d %b")
             (t "%Y"))
       time))))

(defun cmacs-lattice-rooms--line (room)
  "Return the line of ROOM."
  (let* ((unread (or (cmacs-lattice--get 'unread_count room) 0))
         (mentions (or (cmacs-lattice--get 'highlight_count room) 0))
         (flags (cmacs-lattice--get 'flags room))
         (name (truncate-string-to-width (cmacs-lattice-room-name room)
                                         30 nil ?\s "…"))
         (count (cond ((> mentions 0) (format "@%d" mentions))
                      ((> unread 0) (number-to-string unread))
                      (t ""))))
    (propertize
     (concat
      "  " (if (member "encrypted" flags) " "
              (propertize "!" 'help-echo "Not encrypted"))
      ;; whether the other one of a direct chat is there
      (pcase (cmacs-lattice--get 'presence room)
        ("online" (propertize "●" 'face 'cmacs-lattice-online
                              'help-echo "online"))
        ("away" (propertize "◐" 'face 'cmacs-lattice-dim 'help-echo "away"))
        (_ " "))
      (cmacs-lattice--avatar (cmacs-lattice--get 'avatar_mxc room)
                             (cmacs-lattice-account))
      (propertize name 'face (if (> (+ unread mentions) 0)
                                 'cmacs-lattice-unread 'default))
      " "
      (propertize (string-pad count 5 nil t)
                  'face (if (> mentions 0) 'cmacs-lattice-mention
                          'cmacs-lattice-unread))
      "  "
      (propertize (string-pad (cmacs-lattice-rooms--time
                               (cmacs-lattice--get 'last_activity_ms room))
                              6)
                  'face 'cmacs-lattice-dim)
      " "
      (propertize (truncate-string-to-width
                   (cmacs-lattice--one-line
                    (cmacs-lattice--get 'last_message room))
                   80 nil nil "…")
                  'face 'cmacs-lattice-dim)
      "\n")
     'cmacs-lattice-room (cmacs-lattice--get 'room_id room))))

(defun cmacs-lattice-rooms--draw-folders ()
  "Insert the smart folders, if there are any."
  (when cmacs-lattice--folders
    (insert "\n" (propertize "Smart folders\n" 'face 'cmacs-lattice-group))
    (dolist (folder cmacs-lattice--folders)
      (let ((unread (or (cmacs-lattice--get 'unread folder) 0)))
        (insert (propertize
                 (concat "    " (propertize
                                 (string-pad
                                  (truncate-string-to-width
                                   (cmacs-lattice--one-line
                                    (cmacs-lattice--get 'name folder))
                                   30 nil nil "…")
                                  30)
                                 'face (if (> unread 0) 'cmacs-lattice-unread
                                         'default))
                         (if (> unread 0)
                             (propertize (format " %4d" unread)
                                         'face 'cmacs-lattice-unread)
                           "     ")
                         (if (cmacs-lattice--get 'watch folder)
                             (propertize "  watched" 'face 'cmacs-lattice-dim)
                           "")
                         "\n")
                 'cmacs-lattice-folder (cmacs-lattice--get 'id folder)))))))

(defun cmacs-lattice-rooms--draw ()
  "Draw the list again, keeping point on its room."
  (when-let* ((buffer (get-buffer cmacs-lattice-rooms--buffer)))
    (with-current-buffer buffer
      (let* ((inhibit-read-only t)
             (at (get-text-property (point) 'cmacs-lattice-room))
             (line (line-number-at-pos))
             (ids (cmacs-lattice-rooms--groups))
             (folded (cmacs-lattice-rooms--folded))
             (groups nil))
        (dolist (room (cmacs-lattice-rooms--shown))
          (push room (alist-get (cmacs-lattice-rooms--group room ids) groups
                                nil nil #'equal)))
        (erase-buffer)
        (insert (propertize (cmacs-lattice-status) 'face 'cmacs-lattice-dim)
                "\n")
        (when-let* ((held (cmacs-lattice--get 'held (cmacs-lattice--state))))
          (insert (propertize
                   (format "Not sent before lattice closed: %d rooms; \
M-x cmacs-lattice-held\n" (length held))
                   'face 'cmacs-lattice-warning)))
        (when cmacs-lattice-rooms--space
          (insert (propertize
                   (format "The rooms of %s only\n"
                           (cmacs-lattice-room-name
                            (or (cmacs-lattice-room cmacs-lattice-rooms--space)
                                `((room_id . ,cmacs-lattice-rooms--space)))))
                   'face 'cmacs-lattice-dim)))
        (cmacs-lattice-rooms--draw-folders)
        (dolist (id ids)
          (when-let* ((rooms (nreverse (alist-get id groups nil nil
                                                  #'equal))))
            (let* ((closed (member id folded))
                   (unread (cl-count-if #'cmacs-lattice-rooms--unread-p
                                        rooms)))
              (insert "\n" (propertize
                            (format "%s %s (%d%s)\n" (if closed "▸" "▾")
                                    (cmacs-lattice--one-line
                                     (cmacs-lattice-rooms--group-name id))
                                    (length rooms)
                                    (if (and closed (> unread 0))
                                        (format ", %d unread" unread) ""))
                            'face 'cmacs-lattice-group
                            'cmacs-lattice-group id))
              (unless closed
                (dolist (room rooms)
                  (insert (cmacs-lattice-rooms--line room)))))))
        (goto-char (point-min))
        (unless (and at (when-let* ((match (text-property-search-forward
                                            'cmacs-lattice-room at #'equal)))
                          (goto-char (prop-match-beginning match))))
          (goto-char (point-min))
          (forward-line (1- line)))
        (dolist (window (get-buffer-window-list buffer nil t))
          (set-window-point window (point)))))))

(defun cmacs-lattice-rooms--changed (_what)
  "Draw the list soon: a sync brings many changes at once."
  (when (and (get-buffer cmacs-lattice-rooms--buffer)
             (not (timerp cmacs-lattice-rooms--timer)))
    (setq cmacs-lattice-rooms--timer
          (run-at-time 0.1 nil (lambda ()
                                 (setq cmacs-lattice-rooms--timer nil)
                                 (cmacs-lattice-rooms--draw))))))

(add-hook 'cmacs-lattice-avatar-functions #'cmacs-lattice-rooms--changed)

(defvar cmacs-lattice-chat--room)
(defun cmacs-lattice--room-here ()
  "Return the id of the room at point or of this buffer, or ask."
  (cond ((derived-mode-p 'cmacs-lattice-rooms-mode)
         (cmacs-lattice-rooms--at-point))
        ((bound-and-true-p cmacs-lattice-chat--room))
        (t (cdr (let ((choices (cmacs-lattice--room-choices)))
                  (assoc (completing-read "Room: " choices nil t)
                         choices))))))

(defun cmacs-lattice-rooms--at-point ()
  "Return the id of the room at point, or signal an error."
  (or (get-text-property (point) 'cmacs-lattice-room)
      (user-error "No room here")))

(defun cmacs-lattice-rooms-open ()
  "Open the room at point, answer an invitation, or fold the group."
  (interactive)
  (cond
   ((get-text-property (point) 'cmacs-lattice-group)
    (cmacs-lattice-rooms--fold
     (get-text-property (point) 'cmacs-lattice-group)))
   ((get-text-property (point) 'cmacs-lattice-folder)
    (cmacs-lattice-smart-folder
     (get-text-property (point) 'cmacs-lattice-folder)))
   (t
    (let* ((id (cmacs-lattice-rooms--at-point))
           (room (cmacs-lattice-room id)))
      (if (member "invite" (cmacs-lattice--get 'flags room))
          (when (y-or-n-p (format "Join %s? " (cmacs-lattice-room-name room)))
            (cmacs-lattice-join id))
        (require 'cmacs-lattice-chat)
        (cmacs-lattice-open-room id))))))

(defun cmacs-lattice-rooms-mark-read ()
  "Mark the room at point read."
  (interactive)
  (cmacs-lattice-request "room.mark_read"
                         (list :account (cmacs-lattice-account)
                               :room (cmacs-lattice-rooms--at-point))))

(defun cmacs-lattice-rooms-leave ()
  "Leave the room at point, or decline its invitation."
  (interactive)
  (let ((id (cmacs-lattice-rooms--at-point)))
    (when (yes-or-no-p (format "Leave %s? " (cmacs-lattice-room-name
                                             (cmacs-lattice-room id))))
      (cmacs-lattice-request "room.action"
                             (list :account (cmacs-lattice-account)
                                   :room id :action "leave")))))

(defun cmacs-lattice-rooms-next-unread ()
  "Go to the next room with something unread."
  (interactive)
  (let ((start (point)) (found nil))
    (forward-line 1)
    (while (and (not found) (not (eobp)))
      (let ((room (when-let* ((id (get-text-property (point)
                                                     'cmacs-lattice-room)))
                    (cmacs-lattice-room id))))
        (if (and room (> (or (cmacs-lattice--get 'unread_count room) 0) 0))
            (setq found t)
          (forward-line 1))))
    (unless found
      (goto-char start)
      (user-error "Nothing unread below"))))

(defvar-keymap cmacs-lattice-rooms-mode-map
  :doc "Keys of the Matrix room list."
  :parent special-mode-map
  "RET" #'cmacs-lattice-rooms-open
  "TAB" #'cmacs-lattice-rooms-open
  "n" #'next-line
  "p" #'previous-line
  "u" #'cmacs-lattice-rooms-next-unread
  "r" #'cmacs-lattice-rooms-mark-read
  "f" #'cmacs-lattice-find-room
  "j" #'cmacs-lattice-join
  "d" #'cmacs-lattice-direct
  "L" #'cmacs-lattice-rooms-leave
  "a" #'cmacs-lattice-switch-account
  "S" #'cmacs-lattice-sign-in
  "i" 'cmacs-lattice-room-info
  "/" 'cmacs-lattice-search-all
  "s" 'cmacs-lattice-spaces
  "o" #'cmacs-lattice-rooms-space
  "m" #'cmacs-lattice-rooms-move
  "g" #'revert-buffer
  "G" #'cmacs-lattice-rooms-group-menu
  "R" #'cmacs-lattice-mark-all-read
  "H" 'cmacs-lattice-dashboard
  "D" 'cmacs-lattice-directory
  "+" 'cmacs-lattice-create-room
  "?" 'cmacs-lattice-menu-rooms)

(define-derived-mode cmacs-lattice-rooms-mode special-mode "Lattice"
  "The Matrix rooms of the account in use."
  (when (fboundp 'doom-mark-buffer-as-real-h) (doom-mark-buffer-as-real-h))
  (setq-local truncate-lines t
              revert-buffer-function
              (lambda (&rest _)
                (cmacs-lattice--ensure)
                (cmacs-lattice-rooms--draw))))

(defun cmacs-lattice-rooms-previous-unread ()
  "Go to the previous room with something unread."
  (interactive)
  (let ((start (point)) (found nil))
    (while (and (not found) (= 0 (forward-line -1)))
      (let ((room (when-let* ((id (get-text-property (point)
                                                     'cmacs-lattice-room)))
                    (cmacs-lattice-room id))))
        (setq found (and room (> (or (cmacs-lattice--get 'unread_count room)
                                     0)
                                 0)))))
    (unless found
      (goto-char start)
      (user-error "Nothing unread above"))))

(defun cmacs-lattice-rooms-next-group (&optional back)
  "Go to the next group of rooms, or the one before if BACK."
  (interactive)
  (let ((start (point)) (found nil) (step (if back -1 1)))
    (while (and (not found) (= 0 (forward-line step)) (not (eobp)))
      (setq found (get-text-property (point) 'cmacs-lattice-group)))
    (unless found (goto-char start))))

(defun cmacs-lattice-rooms-previous-group ()
  "Go to the group of rooms before."
  (interactive)
  (cmacs-lattice-rooms-next-group t))

(defun cmacs-lattice-rooms-open-other-window ()
  "Open the room at point in another window."
  (interactive)
  (let ((id (cmacs-lattice-rooms--at-point)) (list (current-buffer)))
    (require 'cmacs-lattice-chat)
    (select-window (or (next-window nil 'nomini)
                       (split-window-sensibly) (selected-window)))
    (when (eq (current-buffer) list)
      (select-window (or (split-window-sensibly) (selected-window))))
    (cmacs-lattice-open-room id)))

;;;; Evil and Doom

;; Evil's movement and search stay as they are, and s, f and t are left to
;; evil-snipe.  The list is read-only, so the keys that change text are
;; free.
(declare-function evil-define-key* "evil-core"
                  (state keymap key def &rest bindings))
(declare-function evil-set-initial-state "evil-core" (mode state))

(defun cmacs-lattice-rooms--evil ()
  "Bind the keys for Evil."
  (when (fboundp 'evil-define-key*)
    (evil-set-initial-state 'cmacs-lattice-rooms-mode 'normal)
    (evil-define-key* '(normal motion) cmacs-lattice-rooms-mode-map
                      (kbd "RET") #'cmacs-lattice-rooms-open
                      (kbd "TAB") #'cmacs-lattice-rooms-open
                      [tab] #'cmacs-lattice-rooms-open
                      (kbd "za") #'cmacs-lattice-rooms-open
                      (kbd "o") #'cmacs-lattice-rooms-open-other-window
                      (kbd "C-j") #'next-line
                      (kbd "C-k") #'previous-line
                      (kbd "]]") #'cmacs-lattice-rooms-next-group
                      (kbd "[[") #'cmacs-lattice-rooms-previous-group
                      (kbd "]u") #'cmacs-lattice-rooms-next-unread
                      (kbd "[u") #'cmacs-lattice-rooms-previous-unread
                      (kbd "gr") #'revert-buffer
                      (kbd "gs") #'cmacs-lattice-rooms-space
                      (kbd "gm") #'cmacs-lattice-rooms-group-menu
                      (kbd "r") #'cmacs-lattice-rooms-mark-read
                      (kbd "x") #'cmacs-lattice-mark-all-read
                      (kbd "m") #'cmacs-lattice-rooms-move
                      (kbd "gh") 'cmacs-lattice-dashboard
                      (kbd "i") #'cmacs-lattice-find-room
                      (kbd "g?") 'cmacs-lattice-menu-rooms
                      (kbd "I") 'cmacs-lattice-room-info
                      (kbd "J") #'cmacs-lattice-join
                      (kbd "+") #'cmacs-lattice-direct
                      (kbd "D") #'cmacs-lattice-rooms-leave
                      (kbd "q") #'quit-window)))

(with-eval-after-load 'evil (cmacs-lattice-rooms--evil))

(add-hook 'cmacs-lattice-changed-functions #'cmacs-lattice-rooms--changed)

(defun cmacs-lattice-rooms ()
  "Show the room list."
  (interactive)
  (let ((buffer (get-buffer-create cmacs-lattice-rooms--buffer)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'cmacs-lattice-rooms-mode)
        (cmacs-lattice-rooms-mode)))
    (cmacs-lattice-rooms--draw)
    (pop-to-buffer-same-window buffer)))

(provide 'cmacs-lattice-rooms)
;;; cmacs-lattice-rooms.el ends here
