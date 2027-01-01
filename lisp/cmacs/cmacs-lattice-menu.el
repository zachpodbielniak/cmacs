;;; cmacs-lattice-menu.el --- Every Matrix command, in one place -*- lexical-binding: t; -*-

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

;; The menus (C-c ? in a room, ? in the room list, g? under Evil), the
;; same commands on Doom's localleader, and the slash commands that open
;; something here instead of going to the daemon.
;;
;; One table is the source of the menu and of the localleader, so the two
;; cannot come to differ.

;;; Code:

(require 'transient)
(require 'cmacs-evil)
(require 'cmacs-lattice-game)
(require 'cmacs-lattice-board)
(require 'cmacs-lattice-prefs)
(require 'cmacs-lattice-ai)
(require 'cmacs-lattice-rooms)
(require 'cmacs-lattice-chat)
(require 'cmacs-lattice-page)
(require 'cmacs-lattice-security)
(require 'cmacs-lattice-search)
(require 'cmacs-lattice-message)
(require 'cmacs-lattice-room)
(require 'cmacs-lattice-user)
(require 'cmacs-lattice-call)
(require 'cmacs-lattice-more)

(defconst cmacs-lattice-menu--chat
  '(("c" "send" cmacs-lattice-chat-send)
    ("k" "clear" cmacs-lattice-chat-clear)
    ("L" "send later" cmacs-lattice-chat-send-later)
    ("i" "insert" nil)
    ("if" "file" cmacs-lattice-chat-attach)
    ("it" "text of a file" cmacs-lattice-chat-insert-text)
    ("ip" "clipboard" cmacs-lattice-chat-paste)
    ("ie" "emoji" cmacs-lattice-chat-insert-emoji)
    ("is" "sticker" cmacs-lattice-chat-sticker)
    ("iv" "voice message" cmacs-lattice-chat-voice)
    ("io" "poll" cmacs-lattice-chat-poll)
    ("il" "location" cmacs-lattice-chat-location)
    ("ig" "game" cmacs-lattice-chat-game)
    ("m" "message" nil)
    ("mr" "reply" cmacs-lattice-chat-reply)
    ("me" "edit" cmacs-lattice-chat-edit)
    ("ml" "react" cmacs-lattice-chat-react)
    ("md" "delete" cmacs-lattice-chat-delete)
    ("mt" "thread" cmacs-lattice-chat-thread)
    ("mf" "forward" cmacs-lattice-chat-forward)
    ("mp" "pin" cmacs-lattice-chat-pin)
    ("mo" "play or show" cmacs-lattice-chat-play)
    ("ms" "save its file" cmacs-lattice-chat-save-file)
    ("my" "copy text" cmacs-lattice-chat-copy)
    ("mY" "copy as Org, Markdown" cmacs-lattice-chat-copy-as)
    ("mP" "copy the picture" cmacs-lattice-chat-copy-image)
    ("mu" "copy link" cmacs-lattice-chat-copy-link)
    ("mU" "share with a QR code" cmacs-lattice-chat-share-link)
    ("mv" "its source" cmacs-lattice-chat-source)
    ("mz" "unpin one" cmacs-lattice-chat-unpin)
    ("mX" "send a failed one again" cmacs-lattice-chat-retry)
    ("ma" "all of these" cmacs-lattice-chat-actions)
    ("mw" "who read it" cmacs-lattice-chat-readers)
    ("mx" "drop a failed one" cmacs-lattice-chat-discard)
    ("mF" "read its text file" cmacs-lattice-chat-read-file)
    ("mh" "send what was held" cmacs-lattice-held-send)
    ("mH" "drop what was held" cmacs-lattice-held-discard)
    ("mR" "report" cmacs-lattice-chat-report)
    ("s" "search" nil)
    ("ss" "this room" cmacs-lattice-search)
    ("sa" "every room" cmacs-lattice-search-all)
    ("sf" "files" cmacs-lattice-search-files)
    ("sq" "LQL query" cmacs-lattice-query)
    ("si" "index this room" cmacs-lattice-index-room)
    ("sp" "pinned" cmacs-lattice-pinned)
    ("st" "threads" cmacs-lattice-threads)
    ("sP" "polls" cmacs-lattice-polls)
    ("so" "older messages" cmacs-lattice-chat-older)
    ("su" "first unread" cmacs-lattice-chat-first-unread)
    ("sl" "latest" cmacs-lattice-chat-latest)
    ("sv" "play a video link" cmacs-lattice-chat-open-video)
    ("sQ" "saved queries" cmacs-lattice-saved-queries)
    ("sh" "query again" cmacs-lattice-query-again)
    ("a" "ai" nil)
    ("as" "summarize" cmacs-lattice-chat-summarize)
    ("ar" "summarize since" cmacs-lattice-ai-summarize-range)
    ("ac" "what did I miss" cmacs-lattice-ai-catch-up)
    ("aa" "ask your history" cmacs-lattice-ai-ask)
    ("at" "translate" cmacs-lattice-chat-translate)
    ("ap" "rephrase what I wrote" cmacs-lattice-ai-rephrase)
    ("ao" "to-dos as Org" cmacs-lattice-ai-action-items)
    ("ai" "describe the picture" cmacs-lattice-ai-describe-image)
    ("am" "summarize audio, video" cmacs-lattice-ai-media-summary)
    ("an" "notes of a recording" cmacs-lattice-ai-call-notes)
    ("r" "room" nil)
    ("ri" "settings, members" cmacs-lattice-room-info)
    ("ra" "invite" cmacs-lattice-room-invite-person)
    ("rA" "addresses" cmacs-lattice-room-address)
    ("rD" "public directory" cmacs-lattice-room-listed)
    ("rn" "notifications" cmacs-lattice-room-notify)
    ("rM" "mute on this device" cmacs-lattice-room-mute-here)
    ("rh" "hide its pictures" cmacs-lattice-room-hide-media)
    ("rf" "favourite" cmacs-lattice-room-favourite)
    ("rl" "live locations" cmacs-lattice-chat-live-locations)
    ("rL" "stop sharing mine" cmacs-lattice-chat-stop-location)
    ("re" "export" cmacs-lattice-room-export)
    ("rc" "call" cmacs-lattice-call)
    ("rm" "move to a group" cmacs-lattice-rooms-move)
    ("rw" "widgets" cmacs-lattice-room-widgets)
    ("rp" "emoji and stickers" cmacs-lattice-packs)
    ("e" "custom emoji" nil)
    ("ea" "add" cmacs-lattice-emoji-add)
    ("er" "remove" cmacs-lattice-emoji-remove)
    ("es" "share yours" cmacs-lattice-emoji-share)
    ("ec" "clean up doubled ones" cmacs-lattice-emoji-clean-up)
    ("f" "find room" cmacs-lattice-find-room)
    ("b" "room list" cmacs-lattice))
  "The commands of a room: keys, label, command.
One key and no command names the group its keys start with.")

(defconst cmacs-lattice-menu--rooms
  '(("f" "find room" cmacs-lattice-find-room)
    ("u" "next unread" cmacs-lattice-rooms-next-unread)
    ("r" "this room" nil)
    ("ri" "settings, members" cmacs-lattice-room-info)
    ("rr" "mark read" cmacs-lattice-rooms-mark-read)
    ("rn" "notifications" cmacs-lattice-room-notify)
    ("rM" "mute on this device" cmacs-lattice-room-mute-here)
    ("rf" "favourite" cmacs-lattice-room-favourite)
    ("rl" "leave" cmacs-lattice-rooms-leave)
    ("n" "new" nil)
    ("nj" "join" cmacs-lattice-join)
    ("np" "preview" cmacs-lattice-room-preview)
    ("nk" "ask to join" cmacs-lattice-knock)
    ("nd" "direct chat" cmacs-lattice-direct-with)
    ("nr" "room" cmacs-lattice-create-room)
    ("ns" "space" cmacs-lattice-create-space)
    ("nD" "public directory" cmacs-lattice-directory)
    ("S" "spaces" cmacs-lattice-spaces)
    ("M" "mute a space here" cmacs-lattice-space-mute-here)
    ("H" "not sent before it closed" cmacs-lattice-held)
    ("o" "rooms of a space" cmacs-lattice-rooms-space)
    ("R" "mark all read" cmacs-lattice-mark-all-read)
    ("h" "dashboard" cmacs-lattice-dashboard)
    ("g" "groups" nil)
    ("gm" "move the room" cmacs-lattice-rooms-move)
    ("gg" "change a group" cmacs-lattice-rooms-group-menu)
    ("gr" "rename" cmacs-lattice-rooms-rename-group)
    ("gd" "delete" cmacs-lattice-rooms-delete-group)
    ("s" "search" nil)
    ("sa" "every room" cmacs-lattice-search-all)
    ("sq" "LQL query" cmacs-lattice-query)
    ("ss" "saved queries" cmacs-lattice-saved-queries)
    ("sS" "save a query" cmacs-lattice-save-query)
    ("sh" "query again" cmacs-lattice-query-again)
    ("sp" "query on the dashboard" cmacs-lattice-pin-query)
    ("sA" "ask your history" cmacs-lattice-ai-ask)
    ("sm" "what did I miss" cmacs-lattice-ai-catch-up)
    ("F" "smart folders" nil)
    ("Fo" "open" cmacs-lattice-smart-folder)
    ("Fn" "new" cmacs-lattice-smart-folder-new)
    ("Fe" "change" cmacs-lattice-smart-folder-edit)
    ("Fw" "watch" cmacs-lattice-smart-folder-watch)
    ("Fd" "delete" cmacs-lattice-smart-folder-delete)
    ("l" "scheduled" cmacs-lattice-scheduled)
    ("c" "answer a call" cmacs-lattice-answer)
    ("a" "account" nil)
    ("aa" "settings" cmacs-lattice-settings)
    ("ap" "preferences of lattice" cmacs-lattice-preferences)
    ("ax" "plugins" cmacs-lattice-plugins)
    ("ak" "emoji and stickers" cmacs-lattice-packs)
    ("as" "security" cmacs-lattice-security)
    ("av" "verifications" cmacs-lattice-verifications)
    ("aw" "switch account" cmacs-lattice-switch-account)
    ("ai" "sign in" cmacs-lattice-sign-in)
    ("aq" "sign in with QR" cmacs-lattice-sign-in-qr)
    ("al" "link a device" cmacs-lattice-link-device)
    ("aL" "lock" cmacs-lattice-lock)
    ("aP" "set the PIN" cmacs-lattice-set-pin)
    ("ao" "sign out" cmacs-lattice-sign-out)
    ("ad" "disconnect" cmacs-lattice-disconnect))
  "The commands of the room list; see `cmacs-lattice-menu--chat'.")

(defun cmacs-lattice-menu--columns (table)
  "Return TABLE as the groups of a transient."
  (let ((groups nil) (loose nil))
    (dolist (entry table)
      (pcase-let ((`(,keys ,label ,command) entry))
        (cond ((null command)
               (push (list (concat (upcase (substring label 0 1))
                                   (substring label 1)))
                     groups))
              ((= (length keys) 1)
               (push (list keys label command) loose))
              (t (nconc (car groups) (list (list keys label command)))))))
    (mapcar #'vconcat
            (cons (cons "Here" (nreverse loose)) (nreverse groups)))))

;; transient reads its layout when it is defined
(eval `(transient-define-prefix cmacs-lattice-menu-chat ()
         "What can be done in a Matrix room."
         [,@(cmacs-lattice-menu--columns cmacs-lattice-menu--chat)])
      t)
(eval `(transient-define-prefix cmacs-lattice-menu-rooms ()
         "What can be done with the Matrix rooms and the account."
         [,@(cmacs-lattice-menu--columns cmacs-lattice-menu--rooms)])
      t)

(cmacs-evil-localleader 'cmacs-lattice-chat-mode-map cmacs-lattice-menu--chat)
(cmacs-evil-localleader 'cmacs-lattice-rooms-mode-map
                        cmacs-lattice-menu--rooms)

;;;; Slash commands

(defun cmacs-lattice-menu-run (line)
  "Run LINE, a slash command a widget of the dashboard has.
It was shown and agreed to before.  Outside of a room it asks for one."
  (if (derived-mode-p 'cmacs-lattice-chat-mode)
      nil
    (cmacs-lattice-open-room (cmacs-lattice--room-here)))
  (unless (string-prefix-p "/" line) (setq line (concat "/" line)))
  (unless (cmacs-lattice-chat--command line)
    (cmacs-lattice-chat--send (current-buffer) (list (list :text line)))))

(defun cmacs-lattice-menu--groups (rest)
  "Do /groups with REST: up, down, collapse, expand NAME, rename OLD = NEW."
  (let* ((id (lambda (name)
               (or (cl-find name (cmacs-lattice-rooms--groups) :test #'string-equal-ignore-case
                            :key #'cmacs-lattice-rooms--group-name)
                   (user-error "No group %s" name))))
         (words (split-string rest nil t))
         (name (string-join (cdr words) " ")))
    (pcase (car words)
      ("up" (cmacs-lattice-rooms--shift (funcall id name) -1))
      ("down" (cmacs-lattice-rooms--shift (funcall id name) 1))
      ((or "collapse" "expand")
       (let* ((group (funcall id name))
              (folded (remove group (cmacs-lattice-rooms--folded))))
         (cmacs-lattice-rooms--set-groups
          nil (if (equal (car words) "collapse") (cons group folded)
                (or folded t)))))
      ("rename"
       (pcase-let ((`(,old ,new) (split-string name " *= *" t)))
         (cmacs-lattice-rooms-rename-group (funcall id (or old "")) (or new ""))))
      ("delete" (cmacs-lattice-rooms-delete-group (funcall id name)))
      (_ (message "Groups: %s"
                  (mapconcat #'cmacs-lattice-rooms--group-name
                             (cmacs-lattice-rooms--groups) ", "))))))

(defun cmacs-lattice-menu--export (rest)
  "Export this room; REST is not used: it is asked for."
  (ignore rest)
  (cmacs-lattice-room-export cmacs-lattice-chat--room))

(defun cmacs-lattice-menu--join-call (video)
  "Return a command that opens the call here and joins it, with VIDEO."
  (lambda (_rest)
    (let ((room cmacs-lattice-chat--room)
          (account cmacs-lattice-chat--account))
      (cmacs-lattice-call)
      (cmacs-lattice-call-join room account video))))

(defun cmacs-lattice-menu--in-call (method member key)
  "Return a command for call.METHOD that sets MEMBER.
It is what \"on\" or \"off\" says, or the other of KEY, which is now."
  (lambda (rest)
    (let ((on (pcase rest
                ("on" t) ("off" nil)
                (_ (not (cmacs-lattice--get
                         key (cmacs-lattice-call--state
                              cmacs-lattice-chat--account
                              cmacs-lattice-chat--room)))))))
      (cmacs-lattice-request
       method (list :account cmacs-lattice-chat--account
                    :room cmacs-lattice-chat--room member on)
       (cmacs-lattice--done nil)))))

(setq cmacs-lattice-chat-commands
      `(("search" . cmacs-lattice-search)
        ("searchall" . cmacs-lattice-search-all)
        ("find" . cmacs-lattice-search-files)
        ("query" . cmacs-lattice-query)
        ("directory" . cmacs-lattice-directory)
        ("preview" . cmacs-lattice-room-preview)
        ("export" . cmacs-lattice-menu--export)
        ("sticker" . ,(lambda (_) (cmacs-lattice-chat-sticker)))
        ("voice" . ,(lambda (_) (cmacs-lattice-chat-voice)))
        ("read" . ,(lambda (_) (cmacs-lattice-chat-read-file)))
        ("threads" . ,(lambda (_) (cmacs-lattice-threads)))
        ("thread" . ,(lambda (_) (cmacs-lattice-chat-thread)))
        ("acl" . ,(lambda (_) (cmacs-lattice-room-info)))
        ("restricted" . ,(lambda (_) (cmacs-lattice-room-info)))
        ("upgrade" . ,(lambda (_) (cmacs-lattice-room-info)))
        ("pushers" . ,(lambda (_) (cmacs-lattice-settings)))
        ("space" . ,(lambda (_) (cmacs-lattice-spaces)))
        ("group" . ,(lambda (name)
                      (if (string-empty-p name)
                          (message "This room is in %s"
                                   (cmacs-lattice-rooms--group-name
                                    (cmacs-lattice-rooms--group
                                     (cmacs-lattice-room
                                      cmacs-lattice-chat--room
                                      cmacs-lattice-chat--account))))
                        (cmacs-lattice-rooms-move
                         (or (cl-find name (cmacs-lattice-rooms--groups)
                                      :test #'string-equal-ignore-case
                                      :key #'cmacs-lattice-rooms--group-name)
                             (concat "u." name))
                         cmacs-lattice-chat--room))))
        ("ungroup" . ,(lambda (_) (cmacs-lattice-rooms-move
                                   "rooms" cmacs-lattice-chat--room)))
        ("groups" . cmacs-lattice-menu--groups)
        ("plugins" . ,(lambda (_) (cmacs-lattice-plugins)))
        ("play" . ,(lambda (_) (cmacs-lattice-chat-play)))
        ("lock" . ,(lambda (_) (cmacs-lattice-lock)))
        ("lockpin" . ,(lambda (_) (cmacs-lattice-set-pin)))
        ("call" . ,(cmacs-lattice-menu--join-call nil))
        ("videocall" . ,(cmacs-lattice-menu--join-call t))
        ("answer" . ,(cmacs-lattice-menu--join-call nil))
        ("mute" . ,(cmacs-lattice-menu--in-call "call.mute" :muted 'muted))
        ("camera" . ,(cmacs-lattice-menu--in-call "call.camera" :on 'camera))
        ("screenshare"
         . ,(cmacs-lattice-menu--in-call "call.screen" :on 'screen))
        ("hangup"
         . ,(lambda (_)
              (cmacs-lattice-request
               "call.leave" (list :account cmacs-lattice-chat--account
                                  :room cmacs-lattice-chat--room))))
        ("decline"
         . ,(lambda (_)
              (cmacs-lattice-request
               "call.decline" (list :account cmacs-lattice-chat--account
                                    :room cmacs-lattice-chat--room))))))

(provide 'cmacs-lattice-menu)
;;; cmacs-lattice-menu.el ends here
