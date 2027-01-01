;;; cmacs-lattice-room.el --- Rooms, members and spaces -*- lexical-binding: t; -*-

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

;; What a room is and who is in it, and changing both; making, previewing
;; and exporting rooms; spaces.  What the account may do in a room comes
;; from the daemon as a list, and only that is offered here -- the daemon
;; and the server decide again anyway.

;;; Code:

(require 'cmacs-lattice-page)
(require 'cmacs-lattice-chat)
(require 'cmacs-lattice-security)

(declare-function cmacs-lattice-open-event "cmacs-lattice-search"
                  (room event &optional account))

(defvar cmacs-lattice-room--for nil
  "The (ACCOUNT . ROOM) a page runs a command for, or nil.")

(defun cmacs-lattice-room--here ()
  "Return (ACCOUNT . ROOM) of this chat or of the line of the room list."
  (cond (cmacs-lattice-room--for)
        ((derived-mode-p 'cmacs-lattice-chat-mode)
         (cons cmacs-lattice-chat--account cmacs-lattice-chat--room))
        ((get-text-property (point) 'cmacs-lattice-room)
         (cons (cmacs-lattice-account)
               (get-text-property (point) 'cmacs-lattice-room)))
        (t (user-error "No room here"))))

(defun cmacs-lattice-room--act (room action text &rest plist)
  "Do ACTION in ROOM with PLIST for this page; say TEXT when done."
  (apply #'cmacs-lattice-page-do "room.action" text :room room
         :action action plist))

;;;; Members

(defun cmacs-lattice-room--member-menu (room member can)
  "Ask what to do with MEMBER of ROOM; CAN is what the account may do."
  (let* ((user (cmacs-lattice--get 'user_id member))
         (account cmacs-lattice-page-account)
         (own (equal user account))
         (membership (or (cmacs-lattice--get 'membership member) "join"))
         (ignored (member user (cmacs-lattice--get
                                'ignored_users
                                (cmacs-lattice--state account))))
         (reason (lambda () (let ((why (read-string "Reason: ")))
                              (unless (string-blank-p why) why)))))
    (cmacs-lattice-menu
     (format "%s: " user)
     (list
      (unless own
        (cons "Direct chat" (lambda () (cmacs-lattice-direct user))))
      (cons "Sessions and verification"
            (lambda () (cmacs-lattice-security-user user room)))
      (when-let* ((picture (cmacs-lattice--get 'avatar_mxc member)))
        (cons "Show their picture"
              (lambda ()
                (cmacs-lattice--fetch
                 account picture nil
                 (lambda (data type)
                   (if (null data) (message "lattice: %s" type)
                     (cmacs-lattice--soon #'cmacs-lattice-call--show "image"
                                          data type)))))))
      (cons "Copy the user id" (lambda () (kill-new user)
                                 (message "Copied %s" user)))
      (when (and (member "kick" can) (not own) (equal membership "join"))
        (cons "Remove from the room"
              (lambda ()
                (when (yes-or-no-p (format "Remove %s? " user))
                  (cmacs-lattice-room--act room "kick" "Removed" :user_id user
                                           :text (funcall reason))))))
      (when (and (member "ban" can) (not own))
        (if (equal membership "ban")
            (cons "Lift the ban"
                  (lambda () (cmacs-lattice-room--act
                              room "unban" "Unbanned" :user_id user)))
          (cons "Ban"
                (lambda ()
                  (when (yes-or-no-p (format "Ban %s? " user))
                    (cmacs-lattice-room--act room "ban" "Banned" :user_id user
                                             :text (funcall reason)))))))
      (when (and (member "invite" can) (equal membership "knock"))
        (cons "Let them in"
              (lambda () (cmacs-lattice-room--act
                          room "invite" "Invited" :user_id user))))
      (when (member "set-power-levels" can)
        (cons "Change their power"
              (lambda ()
                (let ((level (read-number
                              "Power (0 member, 50 moderator, 100 admin): "
                              (or (cmacs-lattice--get 'power_level member)
                                  0))))
                  (when (or (not own)
                            (yes-or-no-p "This is your own power; you may \
not get it back.  Change it? "))
                    (cmacs-lattice-room--act
                     room "set_power_level" "Changed" :user_id user
                     :level level))))))
      (unless own
        (cons (if ignored "Stop ignoring" "Ignore: hide all they write")
              (lambda () (cmacs-lattice-page-do
                          "account.ignore_user"
                          (if ignored "No longer ignored" "Ignored")
                          :user_id user :ignore (not ignored)))))
      (unless own
        (cons "Report to the server"
              (lambda ()
                (when (yes-or-no-p (format "Report %s? " user))
                  (cmacs-lattice-page-do "account.report_user" "Reported"
                                         :user_id user
                                         :reason (funcall reason))))))))))

(defun cmacs-lattice-room--draw-members (room can)
  "Draw the members of ROOM; CAN is what the account may do."
  (let ((members (cmacs-lattice-page-get :members)))
    (dolist (group '(("join" . "Members") ("invite" . "Invited")
                     ("knock" . "Ask to join") ("ban" . "Banned")))
      (when-let* ((these (cl-remove-if-not
                          (lambda (m)
                            (equal (or (cmacs-lattice--get 'membership m)
                                       "none")
                                   (car group)))
                          members)))
        (cmacs-lattice-page-heading (format "%s (%d)" (cdr group)
                                            (length these)))
        (dolist (member these)
          (let ((level (or (cmacs-lattice--get 'power_level member) 0)))
            (cmacs-lattice-page-item
             (concat
              (pcase (cmacs-lattice--get 'trust member)
                ("verified" (propertize "✓ " 'face 'success))
                ("identity-changed" (propertize "! " 'face 'error))
                (_ "  "))
              (string-pad (truncate-string-to-width
                           (cmacs-lattice--one-line
                            (or (cmacs-lattice--get 'display_name member)
                                (cmacs-lattice--get 'user_id member)))
                           28 nil nil "…")
                          29)
              (propertize (concat (cmacs-lattice--get 'user_id member)
                                  (cond ((>= level 100) "  admin")
                                        ((>= level 50) "  moderator")
                                        ((/= level 0) (format "  %d" level))
                                        (t ""))
                                  (if-let* ((presence (cmacs-lattice--get
                                                       'presence member)))
                                      (concat "  " presence) ""))
                          'face 'cmacs-lattice-dim))
             (lambda () (cmacs-lattice-room--member-menu room member
                                                         can)))))))))

(defun cmacs-lattice-room--splice (room)
  "Return a function that takes a members.splice event about ROOM."
  (lambda (params)
    (when (equal (cmacs-lattice--get 'room params) room)
      (let* ((splice (cmacs-lattice--get 'splice params))
             (members (plist-get cmacs-lattice-page--data :members))
             (at (min (or (cmacs-lattice--get 'position splice) 0)
                      (length members))))
        (setq cmacs-lattice-page--data
              (plist-put
               cmacs-lattice-page--data :members
               (append (take at members) (cmacs-lattice--get 'added splice)
                       (nthcdr (+ at (or (cmacs-lattice--get 'removed splice)
                                         0))
                               members))))))))

;;;; The room

(defun cmacs-lattice-room--level (account room)
  "Return the notification level of ROOM of ACCOUNT."
  (or (cmacs-lattice--get
       (intern room)
       (cmacs-lattice--get 'rooms (cmacs-lattice--get
                                   'notifications
                                   (cmacs-lattice--state account))))
      "default"))

(defun cmacs-lattice-room--read-list (prompt values)
  "Read with PROMPT a list, separated by spaces, starting with VALUES."
  (split-string (read-string prompt (string-join values " "))))

(declare-function cmacs-lattice-polls "cmacs-lattice-message" ())
(declare-function cmacs-lattice-call--show "cmacs-lattice-call"
                  (kind data type))
(declare-function cmacs-lattice--fetch "cmacs-lattice-chat"
                  (account mxc width callback))
(declare-function cmacs-lattice-search--quote "cmacs-lattice-search" (text))
(declare-function cmacs-lattice-search--run "cmacs-lattice-search"
                  (query room server))
(declare-function cmacs-lattice-room-widgets "cmacs-lattice-board"
                  (&optional room))
(declare-function cmacs-lattice-room-address "cmacs-lattice-more"
                  (what name))
(declare-function cmacs-lattice-room-listed "cmacs-lattice-more" ())
(declare-function cmacs-lattice-room-mute-here "cmacs-lattice-more" ())
(declare-function cmacs-lattice-room-hide-media "cmacs-lattice-more" ())
(defun cmacs-lattice-room--with-chat (room account command)
  "Run COMMAND, which is about the room here, for ROOM of ACCOUNT."
  (let ((cmacs-lattice-room--for (cons account room)))
    (call-interactively command)))

(defun cmacs-lattice-room--draw (room)
  "Draw the page of ROOM."
  (let* ((d (cmacs-lattice-page-get :details))
         (account cmacs-lattice-page-account)
         (can (cmacs-lattice--get 'can d))
         (tags (cmacs-lattice--get 'flags (cmacs-lattice-room room account)))
         (space (cmacs-lattice--get 'space d))
         (edit (lambda (permission action prompt value &optional choices)
                 (when (member permission can)
                   (lambda ()
                     (cmacs-lattice-room--act
                      room action "Changed" :text
                      (if choices (completing-read prompt choices nil t nil nil
                                                   value)
                        (read-string prompt value))))))))
    (cmacs-lattice-page-heading
     (cmacs-lattice--one-line (or (cmacs-lattice--get 'display_name d) room)))
    (cond
     ((null d) (cmacs-lattice-page-note "Asking..."))
     (t
      (when (cmacs-lattice--get 'tombstoned d)
        (cmacs-lattice-page-note
         (concat "This room was replaced"
                 (if-let* ((why (cmacs-lattice--get 'tombstone d)))
                     (concat ": " (cmacs-lattice--one-line why)) "")))
        (when-let* ((next (cmacs-lattice--get 'successor d)))
          (cmacs-lattice-page-button
           "Go to the new room" (lambda () (cmacs-lattice-join next)))))
      (cmacs-lattice-page-field
       "Name" (cmacs-lattice--one-line (cmacs-lattice--get 'name d))
       (funcall edit "set-name" "set_name" "Name: "
                (cmacs-lattice--get 'name d)))
      (cmacs-lattice-page-field
       "Topic" (cmacs-lattice--one-line (cmacs-lattice--get 'topic d))
       (funcall edit "set-topic" "set_topic" "Topic: "
                (cmacs-lattice--get 'topic d)))
      (cmacs-lattice-page-field
       "Picture" (if (cmacs-lattice--get 'avatar_mxc d) "yes" nil)
       (when (member "set-avatar" can)
         (lambda ()
           (cmacs-lattice-room--act
            room "set_avatar" "Changed" :text
            (expand-file-name (read-file-name "Picture: " nil nil t))))))
      (cmacs-lattice-page-field
       "Address" (cmacs-lattice--get 'canonical_alias d)
       (lambda () (cmacs-lattice-room--with-chat
                   room account #'cmacs-lattice-room-address)))
      (when-let* ((others (cmacs-lattice--get 'other_addresses d)))
        (cmacs-lattice-page-field
         "Other addresses" (cmacs-lattice--one-line
                            (string-join others " "))))
      (cmacs-lattice-page-button
       "The public directory"
       (lambda () (cmacs-lattice-room--with-chat
                   room account #'cmacs-lattice-room-listed)))
      (cmacs-lattice-page-field "Id" room
                                (lambda () (kill-new room)
                                  (message "Copied %s" room)))
      (cmacs-lattice-page-field "Version" (cmacs-lattice--get 'version d))
      (cmacs-lattice-page-heading "Who may do what")
      (unless space
        (cmacs-lattice-page-field
         "Encrypted" (if (cmacs-lattice--get 'encrypted d) "yes" "no")
         (when (and (not (cmacs-lattice--get 'encrypted d))
                    (member "enable-encryption" can))
           (lambda ()
             (when (yes-or-no-p "Encrypt this room?  It cannot be undone. ")
               (cmacs-lattice-room--act room "enable_encryption"
                                        "Encrypted"))))))
      (cmacs-lattice-page-field
       "Joining" (or (cmacs-lattice--get 'join_rule d) "unknown")
       (when (member "set-join-rule" can)
         (lambda ()
           (let ((rule (completing-read
                        "Who may join: "
                        '("invite" "public" "knock" "restricted") nil t)))
             (if (equal rule "restricted")
                 (cmacs-lattice-room--act
                  room "set_restricted_join" "Changed"
                  :allow (vconcat (cmacs-lattice-room--read-list
                                   "Members of these rooms or spaces (ids): "
                                   (cmacs-lattice--get 'allowed_rooms d)))
                  :on (and (y-or-n-p "May others ask to join? ") t))
               (cmacs-lattice-room--act room "set_join_rule" "Changed"
                                        :text rule))))))
      (cmacs-lattice-page-field
       "History" (or (cmacs-lattice--get 'history_visibility d) "shared")
       (funcall edit "set-history-visibility" "set_history_visibility"
                "Who reads the history: " nil
                '("shared" "invited" "joined" "world-readable")))
      (cmacs-lattice-page-field
       "Guests" (if (cmacs-lattice--get 'guest_access d) "may join"
                  "may not join")
       (when (member "set-guest-access" can)
         (lambda () (cmacs-lattice-room--act
                     room "set_guest_access" "Changed"
                     :on (not (cmacs-lattice--get 'guest_access d))))))
      (let ((acl (cmacs-lattice--get 'server_acl d)))
        (cmacs-lattice-page-field
         "Servers"
         (if acl (format "allowed: %s; denied: %s"
                         (string-join (cmacs-lattice--get 'allow acl) " ")
                         (or (string-join (cmacs-lattice--get 'deny acl) " ")
                             "none"))
           "all")
         (when (member "set-server-acl" can)
           (lambda ()
             (let ((allow (cmacs-lattice-room--read-list
                           "Servers allowed: "
                           (or (cmacs-lattice--get 'allow acl) '("*"))))
                   (deny (cmacs-lattice-room--read-list
                          "Servers denied: " (cmacs-lattice--get 'deny acl))))
               ;; an empty list shuts everybody out, this server too
               (unless allow (user-error "Nobody could take part any more"))
               (when (yes-or-no-p "Change which servers take part? ")
                 (cmacs-lattice-room--act
                  room "set_server_acl" "Changed" :allow (vconcat allow)
                  :deny (vconcat deny)
                  :on (and (cmacs-lattice--get 'ip_literals acl) t))))))))
      (cmacs-lattice-page-heading "For you")
      (let ((level (cmacs-lattice-room--level account room)))
        (cmacs-lattice-page-field
         "Notifications" level
         (lambda ()
           (cmacs-lattice-page-do
            "notifications.set_room_level" "Changed" :room room :level
            (completing-read "Notify: " '("default" "all" "mentions" "mute")
                             nil t nil nil level)))))
      (unless space
        (cmacs-lattice-page-button
         "Mute it on this device, or let it notify"
         (lambda () (cmacs-lattice-room--with-chat
                     room account #'cmacs-lattice-room-mute-here)))
        (cmacs-lattice-page-button
         "Hide its pictures on this device, or show them"
         (lambda () (cmacs-lattice-room--with-chat
                     room account #'cmacs-lattice-room-hide-media))))
      (dolist (tag '(("Favourite" "favourite" "m.favourite")
                     ("Low priority" "low-priority" "m.lowpriority")))
        (let ((on (member (nth 1 tag) tags)))
          (cmacs-lattice-page-field
           (car tag) (if on "yes" "no")
           (lambda () (cmacs-lattice-page-do "room.tag" "Changed" :room room
                                             :tag (nth 2 tag)
                                             :add (not on))))))
      (cmacs-lattice-page-heading "Actions")
      (when (member "invite" can)
        (cmacs-lattice-page-button
         "Invite somebody"
         (lambda () (cmacs-lattice-room--act
                     room "invite" "Invited"
                     :user_id (read-string "Invite (@name:server): ")))))
      (cmacs-lattice-page-button
       "Copy a link to the room"
       (lambda ()
         (kill-new (concat "https://matrix.to/#/"
                           (url-hexify-string
                            (or (cmacs-lattice--get 'canonical_alias d)
                                room))))
         (message "Copied")))
      (unless space
        (cmacs-lattice-page-button
         "Files"
         (lambda ()
           (cmacs-lattice-search--run
            (concat "attachments | filter room_id == "
                    (cmacs-lattice-search--quote room)
                    ;; another account here may be in the room as well
                    " and account == " (cmacs-lattice-search--quote account)
                    " | sort ts DESC | limit 200 | fields ts, sender_name, \
filename, kind, size, room_id, event_id, room")
            room nil)))
        (cmacs-lattice-page-button
         "Polls" (lambda ()
                   (with-current-buffer (cmacs-lattice-open-room room account)
                     (cmacs-lattice-polls))))
        (cmacs-lattice-page-button
         "Widgets" (lambda () (cmacs-lattice-room-widgets room)))
        (cmacs-lattice-page-button
         "Export the history" (lambda () (cmacs-lattice-room-export room))))
      (when space
        (cmacs-lattice-page-button
         "Rooms of this space" (lambda () (cmacs-lattice-space room))))
      (when (member "upgrade" can)
        (cmacs-lattice-page-button
         "Upgrade to a new room version"
         (lambda ()
           (let ((version (read-string "Version: " "12")))
             (when (yes-or-no-p "This makes a new room and closes this one; \
members have to follow.  Upgrade? ")
               (cmacs-lattice-room--act room "upgrade" "Upgraded"
                                        :text version))))))
      (cmacs-lattice-page-button
       "Report this room"
       (lambda ()
         (let ((why (read-string "Because: ")))
           (when (yes-or-no-p "Report this room to the server? ")
             (cmacs-lattice-room--act room "report" "Reported" :text why)))))
      (cmacs-lattice-page-button
       "Leave"
       (lambda ()
         (when (yes-or-no-p "Leave this room? ")
           (cmacs-lattice-room--act room "leave" "Left"))))
      (when (member (cmacs-lattice--get 'membership d) '("leave" "ban"))
        (cmacs-lattice-page-button
         "Forget it, and its history here"
         (lambda ()
           (when (yes-or-no-p "Forget this room? ")
             (cmacs-lattice-room--act room "forget" "Forgotten")))))
      (cmacs-lattice-room--draw-members room can)))))

(defun cmacs-lattice-room-info (&optional room account)
  "Show ROOM of ACCOUNT, by default the one here: settings and members."
  (interactive)
  (unless room
    (let ((here (cmacs-lattice-room--here)))
      (setq account (car here) room (cdr here))))
  (cmacs-lattice-page
   (format "room %s" (cmacs-lattice-room-name
                      (or (cmacs-lattice-room room account)
                          `((room_id . ,room)))))
   (lambda () (cmacs-lattice-room--draw room))
   :account account
   :events `((accounts) (rooms)
             ("members.splice" . ,(cmacs-lattice-room--splice room))
             ("room.details"
              . ,(lambda (params)
                   (when (equal (cmacs-lattice--get 'room params) room)
                     (setq cmacs-lattice-page--data
                           (plist-put cmacs-lattice-page--data :details
                                      (cmacs-lattice--get 'details
                                                          params)))))))
   :open (lambda ()
           (setq cmacs-lattice-page--data
                 (plist-put cmacs-lattice-page--data :members nil))
           (cmacs-lattice-page-ask :details "room.open" :room room)
           (cmacs-lattice-request
            "members.open" (list :account cmacs-lattice-page-account
                                 :room room)
            #'ignore))))

(defun cmacs-lattice-room-notify (level)
  "Set when the room here notifies you: LEVEL."
  (interactive (list (completing-read
                      "Notify: " '("default" "all" "mentions" "mute") nil t)))
  (let ((here (cmacs-lattice-room--here)))
    (cmacs-lattice-request
     "notifications.set_room_level"
     (list :account (car here) :room (cdr here) :level level)
     (cmacs-lattice--done (format "Notifications: %s" level)))))

(defun cmacs-lattice-room-favourite ()
  "Make the room here a favourite, or no longer."
  (interactive)
  (let* ((here (cmacs-lattice-room--here))
         (on (member "favourite" (cmacs-lattice--get
                                  'flags (cmacs-lattice-room (cdr here)
                                                             (car here))))))
    (cmacs-lattice-request
     "room.tag" (list :account (car here) :room (cdr here)
                      :tag "m.favourite" :add (not on))
     (cmacs-lattice--done (if on "No longer a favourite" "A favourite")))))

(defun cmacs-lattice-room-invite (user)
  "Invite USER to the room here."
  (interactive (list (read-string "Invite (@name:server): ")))
  (let ((here (cmacs-lattice-room--here)))
    (cmacs-lattice-request
     "room.action" (list :account (car here) :room (cdr here)
                         :action "invite" :user_id user)
     (cmacs-lattice--done "Invited"))))

(defun cmacs-lattice-room-export (room)
  "Write the history of ROOM to a file, which is not encrypted."
  (interactive (list (cdr (cmacs-lattice-room--here))))
  (let* ((account (if (derived-mode-p 'cmacs-lattice-page-mode)
                      cmacs-lattice-page-account
                    (car (cmacs-lattice-room--here))))
         (format (completing-read "As: " '("org" "json" "html" "text") nil t
                                  nil nil "org"))
         (path (expand-file-name
                (read-file-name "To: " nil nil nil
                                (concat (replace-regexp-in-string
                                         "[^[:alnum:]_-]+" "_"
                                         (cmacs-lattice-room-name
                                          (cmacs-lattice-room room account)))
                                        "." (if (equal format "text") "txt"
                                              format)))))
         (days (read-number "Days back (0: everything): " 0))
         (media (y-or-n-p "With pictures and files? ")))
    (when (file-remote-p path)
      (user-error "The daemon writes the file, and cannot write there"))
    (when (and (or (not (file-exists-p path))
                   (yes-or-no-p (format "Replace %s? " path)))
               (yes-or-no-p "The file is readable by everybody who gets it, \
also what was encrypted.  Write it? "))
      (message "Exporting...")
      (cmacs-lattice-request
       "room.export"
       (list :account account :room room :format format :path path
             :since (if (> days 0)
                        (truncate (* 1000 (- (float-time) (* 86400 days))))
                      0)
             :media (and media t) :state t :confirmed t)
       (lambda (result error)
         (message "%s" (if error (concat "lattice: "
                                         (plist-get error :message))
                         (format "%d messages in %s"
                                 (or (cmacs-lattice--get 'events result) 0)
                                 path))))))))

;;;; Making and joining rooms

(defun cmacs-lattice-create-room (name topic public encrypted invite)
  "Make a room NAME about TOPIC, PUBLIC or not, ENCRYPTED or not.
INVITE is a list of user ids."
  (interactive
   (let* ((name (read-string "Name: ")) (topic (read-string "Topic: "))
          (public (y-or-n-p "May everybody join? ")))
     (list name topic public
           (y-or-n-p (if public "Encrypted (new members read no history)? "
                       "Encrypted? "))
           (split-string (read-string "Invite (ids, or empty): ")))))
  (cmacs-lattice-request
   "room.create"
   (list :account (cmacs-lattice-account) :name name
         :topic (unless (string-blank-p topic) topic)
         :public (and public t) :encrypted (and encrypted t)
         :invite (and invite (vconcat invite)))
   #'cmacs-lattice--made-room))

(defun cmacs-lattice-room-preview (room &optional via)
  "Show what ROOM, an alias or an id, is before joining it, through VIA."
  (interactive (list (read-string "Room (#name:server): ")))
  (let ((via (and via (vconcat via))))
    (cmacs-lattice-page
     "preview"
     (lambda ()
       (let ((p (cmacs-lattice--get 'preview
                                    (cmacs-lattice-page-get :preview))))
         (cmacs-lattice-page-heading
          (if p (cmacs-lattice-room-name p) room))
         (when p
           (cmacs-lattice-page-field "Topic" (cmacs-lattice--one-line
                                              (cmacs-lattice--get 'topic p)))
           (cmacs-lattice-page-field "Members" (cmacs-lattice--get 'members p))
           (cmacs-lattice-page-field "Kind" (if (cmacs-lattice--get 'space p)
                                                "space" "room"))
           (cmacs-lattice-page-field
            "Encrypted" (if (cmacs-lattice--get 'encrypted p) "yes" "no"))
           (cmacs-lattice-page-field "Joining"
                                     (or (cmacs-lattice--get 'join_rule p)
                                         "unknown")))
         (insert "\n")
         (cond
          ((equal (cmacs-lattice--get 'membership p) "join")
           (cmacs-lattice-page-button
            "Open" (lambda () (cmacs-lattice-open-room
                               (cmacs-lattice--get 'room_id p)))))
          ((member (cmacs-lattice--get 'join_rule p)
                   '("knock" "knock-restricted"))
           (cmacs-lattice-page-button
            "Ask to join" (lambda () (cmacs-lattice-knock room via))))
          (t (cmacs-lattice-page-button
              "Join"
              (lambda ()
                (cmacs-lattice-request
                 "room.join" (list :account cmacs-lattice-page-account
                                   :room room :via via)
                 #'cmacs-lattice--made-room)))))))
     :open (lambda () (cmacs-lattice-page-ask :preview "room.preview"
                                              :room room :via via)))))

(defun cmacs-lattice-knock (room &optional via)
  "Ask to join ROOM, through the servers VIA."
  (interactive (list (read-string "Ask to join (#name:server): ")))
  (let ((why (read-string "Say why: ")))
    (cmacs-lattice-request
     "room.knock" (list :account (cmacs-lattice-account) :room room :via via
                        :reason (unless (string-blank-p why) why))
     (cmacs-lattice--done "Asked; you are told when they let you in"))))

;;;; Spaces

(defun cmacs-lattice-spaces ()
  "Show the spaces."
  (interactive)
  (cmacs-lattice-page
   "spaces"
   (lambda ()
     (cmacs-lattice-page-heading "Spaces")
     (let ((spaces (cl-remove-if-not
                    (lambda (room) (member "space" (cmacs-lattice--get
                                                    'flags room)))
                    (cmacs-lattice-rooms-of cmacs-lattice-page-account))))
       (unless spaces (cmacs-lattice-page-note "None."))
       (dolist (space spaces)
         (cmacs-lattice-page-item
          (cmacs-lattice-room-name space)
          (lambda () (cmacs-lattice-space
                      (cmacs-lattice--get 'room_id space)))))
       (insert "\n")
       (cmacs-lattice-page-button "Make a space"
                                  (lambda ()
                                    (call-interactively
                                     #'cmacs-lattice-create-space)))))
   :events '(rooms)))

(defun cmacs-lattice-create-space (name topic public)
  "Make a space NAME about TOPIC, PUBLIC or not."
  (interactive (list (read-string "Name: ") (read-string "Topic: ")
                     (y-or-n-p "May everybody join? ")))
  (cmacs-lattice-request
   "space.create" (list :account (cmacs-lattice-account) :name name
                        :topic (unless (string-blank-p topic) topic)
                        :public (and public t))
   (lambda (result error)
     (if error (message "lattice: %s" (plist-get error :message))
       (cmacs-lattice--soon #'cmacs-lattice-space
                            (cmacs-lattice--get 'room result))))))

(defun cmacs-lattice-space (space)
  "Show the rooms of SPACE, an id."
  (let ((name (cmacs-lattice-room-name
               (or (cmacs-lattice-room space) `((room_id . ,space))))))
    (cmacs-lattice-page
     (format "space %s" name)
     (lambda ()
       (cmacs-lattice-page-heading name)
       (let* ((answer (cmacs-lattice-page-get :children))
              (children (cmacs-lattice--get 'children answer)))
         (unless answer (cmacs-lattice-page-note "Asking..."))
         (dolist (child children)
           (let ((id (cmacs-lattice--get 'room_id child)))
             (unless (equal id space)
               (cmacs-lattice-page-item
                (concat
                 (if (cmacs-lattice--get 'joined child) "● " "○ ")
                 (string-pad (truncate-string-to-width
                              (cmacs-lattice-room-name child) 30 nil nil "…")
                             31)
                 (propertize
                  (concat (format "%5d  " (or (cmacs-lattice--get 'members
                                                                  child) 0))
                          (if (cmacs-lattice--get 'space child) "space  " "")
                          (if (cmacs-lattice--get 'suggested child)
                              "suggested  " "")
                          (truncate-string-to-width
                           (cmacs-lattice--one-line
                            (cmacs-lattice--get 'topic child))
                           60 nil nil "…"))
                  'face 'cmacs-lattice-dim))
                (lambda ()
                  (cmacs-lattice-menu
                   (format "%s: " (cmacs-lattice-room-name child))
                   (list
                    (cond
                     ((cmacs-lattice--get 'space child)
                      (cons "Open the space" (lambda ()
                                               (cmacs-lattice-space id))))
                     ((cmacs-lattice--get 'joined child)
                      (cons "Open" (lambda () (cmacs-lattice-open-room id)))))
                    (unless (cmacs-lattice--get 'joined child)
                      (cons "Look at it, or join"
                            (lambda () (cmacs-lattice-room-preview
                                        id (cmacs-lattice--get 'via child)))))
                    (cons "Take it out of this space"
                          (lambda ()
                            (when (yes-or-no-p "Take it out? ")
                              (cmacs-lattice-room--act
                               space "remove_child" "Taken out"
                               :text id)))))))))))
         (insert "\n")
         (cmacs-lattice-page-button
          "Add a room"
          (lambda ()
            (let ((choices (cmacs-lattice--room-choices)))
              (cmacs-lattice-room--act
               space "add_child" "Added" :text
               (cdr (assoc (completing-read "Room: " choices nil t) choices))
               :on (and (y-or-n-p "Suggest it to members? ") t)))))
         (cmacs-lattice-page-button
          "Settings and members"
          (lambda () (cmacs-lattice-room-info space
                                              cmacs-lattice-page-account)))))
     :open (lambda () (cmacs-lattice-page-ask :children "space.children"
                                              :room space :limit 200)))))

(provide 'cmacs-lattice-room)
;;; cmacs-lattice-room.el ends here
