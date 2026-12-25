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

(defconst cmacs-lattice-rooms--buffer "*lattice*")
(defvar cmacs-lattice-rooms--timer nil)
(defvar-local cmacs-lattice-rooms--folded nil
  "The names of the groups that are folded.")

(defun cmacs-lattice-rooms--group (room)
  "Return the group of ROOM."
  (let ((flags (cmacs-lattice--get 'flags room)))
    (cond ((member "invite" flags) "Invitations")
          ((member "favourite" flags) "Favourites")
          ((member "low-priority" flags) "Low priority")
          ((member "dm" flags) "People")
          (t "Rooms"))))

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
      "  " (if (member "encrypted" flags) " " "!") " "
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

(defun cmacs-lattice-rooms--draw ()
  "Draw the list again, keeping point on its room."
  (when-let* ((buffer (get-buffer cmacs-lattice-rooms--buffer)))
    (with-current-buffer buffer
      (let* ((inhibit-read-only t)
             (at (get-text-property (point) 'cmacs-lattice-room))
             (line (line-number-at-pos))
             (groups nil))
        (dolist (room (cmacs-lattice-rooms-of (cmacs-lattice-account)))
          (unless (seq-intersection (cmacs-lattice--get 'flags room)
                                    '("space" "smart-folder"))
            (push room (alist-get (cmacs-lattice-rooms--group room) groups
                                  nil nil #'equal))))
        (erase-buffer)
        (insert (propertize (cmacs-lattice-status) 'face 'cmacs-lattice-dim)
                "\n")
        (dolist (name '("Invitations" "Favourites" "People" "Rooms"
                        "Low priority"))
          (when-let* ((rooms (nreverse (alist-get name groups nil nil
                                                  #'equal)))
                      (folded (if (member name cmacs-lattice-rooms--folded)
                                  1 0)))
            (insert "\n" (propertize (format "%s %s (%d)\n"
                                             (if (= folded 1) "▸" "▾") name
                                             (length rooms))
                                     'face 'cmacs-lattice-group
                                     'cmacs-lattice-group name))
            (when (= folded 0)
              (dolist (room rooms)
                (insert (cmacs-lattice-rooms--line room))))))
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

(defun cmacs-lattice-rooms--at-point ()
  "Return the id of the room at point, or signal an error."
  (or (get-text-property (point) 'cmacs-lattice-room)
      (user-error "No room here")))

(defun cmacs-lattice-rooms-open ()
  "Open the room at point, answer an invitation, or fold the group."
  (interactive)
  (if-let* ((group (get-text-property (point) 'cmacs-lattice-group)))
      (progn
        (setq cmacs-lattice-rooms--folded
              (if (member group cmacs-lattice-rooms--folded)
                  (delete group cmacs-lattice-rooms--folded)
                (cons group cmacs-lattice-rooms--folded)))
        (cmacs-lattice-rooms--draw))
    (let* ((id (cmacs-lattice-rooms--at-point))
           (room (cmacs-lattice-room id)))
      (if (member "invite" (cmacs-lattice--get 'flags room))
          (when (y-or-n-p (format "Join %s? " (cmacs-lattice-room-name room)))
            (cmacs-lattice-join id))
        (require 'cmacs-lattice-chat)
        (cmacs-lattice-open-room id)))))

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
  "S" #'cmacs-lattice-sign-in)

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
                      (kbd "r") #'cmacs-lattice-rooms-mark-read
                      (kbd "i") #'cmacs-lattice-find-room
                      (kbd "J") #'cmacs-lattice-join
                      (kbd "+") #'cmacs-lattice-direct
                      (kbd "D") #'cmacs-lattice-rooms-leave
                      (kbd "q") #'quit-window)))

(with-eval-after-load 'evil (cmacs-lattice-rooms--evil))

(cmacs-evil-localleader
 'cmacs-lattice-rooms-mode-map
 '(("f" "find room" cmacs-lattice-find-room)
   ("u" "next unread" cmacs-lattice-rooms-next-unread)
   ("r" "mark read" cmacs-lattice-rooms-mark-read)
   ("j" "join" cmacs-lattice-join)
   ("d" "direct chat" cmacs-lattice-direct)
   ("l" "leave" cmacs-lattice-rooms-leave)
   ("a" "account" cmacs-lattice-switch-account)
   ("s" "sign in" cmacs-lattice-sign-in)
   ("q" "disconnect" cmacs-lattice-disconnect)))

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
