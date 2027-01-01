;;; cmacs-lattice-more.el --- Emoji, addresses, and what this device hides -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; What lattice has grown since 0.55, for the client in Emacs:
;;
;;   - custom emoji one at a time: made of a picture, removed, shared with
;;     a room, and the user's doubled ones cleaned up;
;;   - a room's addresses, and its place in the public directory;
;;   - a room or a space muted on this device, and a room whose pictures
;;     wait to be asked for;
;;   - messages an earlier run of lattice did not send, which are held
;;     until somebody sends or drops them;
;;   - a text file somebody sent, read without saving it;
;;   - people to choose from where somebody is named.
;;
;; The daemon decides all of it; this asks and shows.  "This device" is
;; lattice's configuration on it, so every lattice window here follows.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-lattice)
(require 'cmacs-lattice-page)
(require 'cmacs-lattice-chat)
(require 'cmacs-lattice-room)

(defun cmacs-lattice-more--here (&rest plist)
  "Return PLIST with the account and the room here."
  (let ((here (cmacs-lattice-room--here)))
    (append (list :account (car here) :room (cdr here)) plist)))


;;;; Custom emoji

(defun cmacs-lattice-more--own-packs (packs room)
  "Return the emoji in PACKS that may be removed, for ROOM or the account.
Each is a plist as `cmacs-lattice-chat--packs' gives them, with `:room'
and `:state_key' of the pack it is in."
  (cl-loop for pack in packs
           for of = (cmacs-lattice--get 'room pack)
           when (or (null of) (equal of room))
           append (mapcar (lambda (image)
                            (append (list :room of :state_key
                                          (cmacs-lattice--get 'state_key
                                                              pack))
                                    image))
                          (cmacs-lattice-chat--packs `((packs ,pack))))))

(defun cmacs-lattice-emoji-add (files for-room)
  "Make a custom emoji of each of FILES, pictures.
With FOR-ROOM everybody in the room here can use them, else they are
yours alone.  The name of each is asked for."
  (interactive
   (list (let (files)
           (while (let ((file (read-file-name
                               (if files "Another picture (RET: no more): "
                                 "Picture: ")
                               nil "" nil "")))
                    (unless (or (string-empty-p file)
                                (file-directory-p file))
                      (push (expand-file-name file) files))))
           (nreverse files))
         (y-or-n-p "For everybody in this room (else only for you)? ")))
  (unless files (user-error "No picture"))
  (let* ((names (mapcar
                 (lambda (file)
                   (unless (file-readable-p file)
                     (user-error "%s cannot be read" file))
                   (let ((name (read-string
                                (format "Name of %s: "
                                        (file-name-nondirectory file))
                                (replace-regexp-in-string
                                 "[^A-Za-z0-9_-]+" "_" (file-name-base file)))))
                     (string-trim name ":" ":")))
                 files))
         (here (cmacs-lattice-more--here)))
    (cmacs-lattice-request
     "emotes.add" (list :account (plist-get here :account)
                        :room (and for-room (plist-get here :room))
                        :shortcodes (vconcat names) :paths (vconcat files))
     (cmacs-lattice-more--emoji-done
      (format "Added %s" (mapconcat (lambda (n) (format ":%s:" n)) names
                                    " "))))))

(defun cmacs-lattice-more--emoji-done (text)
  "Return a callback that says TEXT and has the emoji asked for again."
  (let ((done (cmacs-lattice--done text)))
    (lambda (result error)
      (funcall done result error)
      (unless error (cmacs-lattice-more--forget-emoji)))))

(defun cmacs-lattice-more--forget-emoji ()
  "Have every conversation ask for its custom emoji again when needed."
  (dolist (buffer (cmacs-lattice-chat--buffers nil nil))
    (with-current-buffer buffer (setq cmacs-lattice-chat--emotes nil))))

(defun cmacs-lattice-emoji-remove ()
  "Remove a custom emoji of yours, or of the room here."
  (interactive)
  (let* ((here (cmacs-lattice-more--here))
         (room (plist-get here :room)))
    (cmacs-lattice-request
     "emotes.open" here
     (lambda (result error)
       (if error (message "lattice: %s" (plist-get error :message))
         (cmacs-lattice--soon #'cmacs-lattice-more--remove-one here
                              (cmacs-lattice-more--own-packs
                               (cmacs-lattice--get 'packs result) room)))))))

(defun cmacs-lattice-more--remove-one (here images)
  "Ask which of IMAGES to remove; HERE is the account and the room."
  (unless images (user-error "There is no custom emoji to remove"))
  (let* ((choices (mapcar
                   (lambda (image)
                     (cons (format ":%s:  (%s)" (plist-get image :code)
                                   (if (plist-get image :room) "the room's"
                                     "yours"))
                           image))
                   images))
         (image (cdr (assoc (completing-read "Remove: " choices nil t)
                            choices))))
    (when (and image
               (yes-or-no-p
                (format "Remove :%s:%s? " (plist-get image :code)
                        (if (plist-get image :room) " for everybody" ""))))
      (cmacs-lattice-request
       "emotes.remove" (list :account (plist-get here :account)
                             :room (plist-get image :room)
                             :state_key (plist-get image :state_key)
                             :shortcode (plist-get image :code))
       (cmacs-lattice-more--emoji-done "Removed")))))

(defun cmacs-lattice-emoji-share ()
  "Give your own custom emoji to everybody in the room here.
Those the room has already are left out; you keep yours."
  (interactive)
  (let ((here (cmacs-lattice-more--here)))
    (when (yes-or-no-p "Share your emoji with everybody in this room? ")
      (cmacs-lattice-request
       "emotes.share" here (cmacs-lattice-more--emoji-done "Shared")))))

(defun cmacs-lattice-emoji-clean-up ()
  "Remove your copies of custom emoji that the room here has too.
The pictures are compared first; one that only has the same name stays."
  (interactive)
  (let ((here (cmacs-lattice-more--here)))
    (message "Comparing the pictures...")
    (cmacs-lattice-request
     "emotes.compare" here
     (lambda (result error)
       (if error (message "lattice: %s" (plist-get error :message))
         (cmacs-lattice--soon
          #'cmacs-lattice-more--clean-up here
          (cmacs-lattice--get 'same result)
          (cmacs-lattice--get 'different result)))))))

(defun cmacs-lattice-more--clean-up (here same different)
  "Ask whether to remove SAME, and tell of DIFFERENT; HERE is where."
  (let ((names (lambda (list) (mapconcat (lambda (n) (format ":%s:" n)) list
                                         " "))))
    (cond
     ((null same)
      (message "Nothing is doubled%s"
               (if different (format "; same name, another picture: %s"
                                     (funcall names different))
                 "")))
     ((yes-or-no-p (format "Remove your copies of %s? " (funcall names same)))
      (cmacs-lattice-request
       "emotes.remove_doubled" (append here
                                       (list :shortcodes (vconcat same)))
       (cmacs-lattice-more--emoji-done "Removed"))))))


;;;; Addresses

(defun cmacs-lattice-more--address (name account)
  "Return NAME as an address, on the server of ACCOUNT if it names none."
  (let ((name (string-trim name)))
    (when (string-empty-p (string-remove-prefix "#" name))
      (user-error "No address"))
    (concat (if (string-prefix-p "#" name) "" "#") name
            (if (string-search ":" name) ""
              (concat ":" (replace-regexp-in-string "\\`[^:]*:" ""
                                                    account))))))

(defun cmacs-lattice-room-address (what name)
  "Do WHAT with the address NAME of the room here.
add and remove are about the server's directory of names; main is the
address the room goes by, publish and unpublish the others it says it
has."
  (interactive
   (let ((what (completing-read "Addresses: "
                                '("add" "remove" "main" "publish"
                                  "unpublish")
                                nil t)))
     (list what
           (read-string (if (equal what "main")
                            "Main address (empty: none): " "Address: ")
                        "#"))))
  (let* ((here (cmacs-lattice-more--here))
         (account (plist-get here :account))
         (none (and (equal what "main") (member name '("" "#"))))
         (address (unless none (cmacs-lattice-more--address name account)))
         (done (cmacs-lattice--done
                (format "%s: %s" what (or address "none"))))
         (act (lambda (&rest plist)
                (cmacs-lattice-request "room.action" (append here plist)
                                       done))))
    (pcase what
      ("add" (funcall act :action "add_address" :text address))
      ("remove" (funcall act :action "remove_address" :text address))
      (_
       ;; what is published is written as a whole, so it is asked first
       (cmacs-lattice-request
        "room.open" here
        (lambda (result error)
          (if error (funcall done nil error)
            (let* ((d (or (cmacs-lattice--get 'details result) result))
                   (main (cmacs-lattice--get 'canonical_alias d))
                   (others (remove address
                                   (cmacs-lattice--get 'other_addresses d))))
              (pcase what
                ("main" (setq main address))
                ("publish" (setq others (append others (list address)))))
              (funcall act :action "publish_addresses" :text main
                       :others (vconcat others))))))))))

(defun cmacs-lattice-room-listed ()
  "Show the addresses of the room here, and list it publicly or not."
  (interactive)
  (let ((here (cmacs-lattice-more--here)))
    (cmacs-lattice-request
     "room.action" (append here (list :action "load_addresses"))
     (lambda (result error)
       (if error (message "lattice: %s" (plist-get error :message))
         (cmacs-lattice--soon #'cmacs-lattice-more--listed here result))))))

(defun cmacs-lattice-more--listed (here result)
  "Say what RESULT knows of the room of HERE, and offer the other."
  (let ((listed (cmacs-lattice--get 'listed result))
        (names (cmacs-lattice--get 'addresses result)))
    (when (yes-or-no-p
           (format "Addresses: %s.  It is %s the public directory; %s? "
                   (if names (string-join names " ") "none")
                   (if listed "in" "not in")
                   (if listed "take it out" "list it for everybody")))
      (cmacs-lattice-request
       "room.action" (append here (list :action "set_listed"
                                        :on (not listed)))
       (cmacs-lattice--done (if listed "Not listed" "Listed"))))))


;;;; What this device mutes and hides

(defvar cmacs-lattice-more--hidden 'unknown
  "The rooms whose pictures wait to be asked for, or `unknown'.")

(defun cmacs-lattice-more--option (config key)
  "Return the value of the option KEY in CONFIG, a config.list answer."
  (cmacs-lattice--get
   'value (cl-find key (cmacs-lattice--get 'options config) :test #'equal
                   :key (lambda (option) (cmacs-lattice--get 'key option)))))

(defun cmacs-lattice-more--toggle (key id on off &optional after)
  "Put ID into the list option KEY of this device, or take it out.
Say ON or OFF; AFTER is called with the new list."
  (cmacs-lattice-request
   "config.list" nil
   (lambda (config error)
     (if error (message "lattice: %s" (plist-get error :message))
       (let* ((list (cmacs-lattice-more--option config key))
              (there (member id list))
              (new (if there (remove id list) (append list (list id)))))
         (cmacs-lattice-request
          "config.set" (list :key key :values (vconcat new))
          (lambda (result problem)
            (funcall (cmacs-lattice--done (if there off on)) result problem)
            (when (and after (null problem)) (funcall after new)))))))))

(defun cmacs-lattice-room-mute-here ()
  "Mute the room here on this device, or let it notify again.
Your other devices are not changed; `cmacs-lattice-room-notify' is for
all of them."
  (interactive)
  (cmacs-lattice-more--toggle
   "notifications.muted_rooms" (cdr (cmacs-lattice-room--here))
   "Muted on this device" "It notifies again on this device"))

(defun cmacs-lattice-space-mute-here (space)
  "Mute the rooms of SPACE on this device, or let them notify again."
  (interactive
   (list
    (let ((choices
           (cl-loop for room in (cmacs-lattice-rooms-of
                                 (cmacs-lattice-account))
                    when (member "space" (cmacs-lattice--get 'flags room))
                    collect (cons (cmacs-lattice-room-name room)
                                  (cmacs-lattice--get 'room_id room)))))
      (unless choices (user-error "No spaces"))
      (cdr (assoc (completing-read "Space: " choices nil t) choices)))))
  (cmacs-lattice-more--toggle
   "notifications.muted_spaces" space
   "Muted on this device" "It notifies again on this device"))

(defun cmacs-lattice-more--take-hidden (rooms)
  "Take ROOMS, those whose pictures are hidden, and draw what changed."
  (let ((old cmacs-lattice-more--hidden))
    (setq cmacs-lattice-more--hidden rooms)
    (dolist (buffer (cmacs-lattice-chat--buffers nil nil))
      (with-current-buffer buffer
        (when (or (eq old 'unknown)
                  (not (eq (not (member cmacs-lattice-chat--room old))
                           (not (member cmacs-lattice-chat--room rooms)))))
          (clrhash cmacs-lattice-chat--images)
          (cmacs-lattice-chat--drawing
            (ewoc-refresh cmacs-lattice-chat--ewoc)))))))

(defun cmacs-lattice-room-hide-media ()
  "Hide the pictures of the room here on this device, or show them.
Hidden, none is downloaded until you ask for it with
\\[cmacs-lattice-chat-play]."
  (interactive)
  (cmacs-lattice-more--toggle
   "media.hidden_rooms" (cdr (cmacs-lattice-room--here))
   "Its pictures are hidden on this device" "Its pictures are shown"
   #'cmacs-lattice-more--take-hidden))

(defun cmacs-lattice-more--media-hidden-p (room)
  "Return non-nil when the pictures of ROOM wait to be asked for.
Until the daemon has said which do, all of them."
  (or (eq cmacs-lattice-more--hidden 'unknown)
      (member room cmacs-lattice-more--hidden)))

(setq cmacs-lattice-chat-media-hidden-function
      #'cmacs-lattice-more--media-hidden-p)

(defun cmacs-lattice-more--connected (what)
  "Ask which rooms hide their pictures when WHAT is a new connection."
  (when (eq what 'connection)
    (if (not (cmacs-lattice-connected-p))
        (setq cmacs-lattice-more--hidden 'unknown)
      (cmacs-lattice-request
       "config.list" nil
       (lambda (config _error)
         ;; an older daemon has no such option, and hides none
         (cmacs-lattice-more--take-hidden
          (cmacs-lattice-more--option config "media.hidden_rooms")))))))

(add-hook 'cmacs-lattice-changed-functions #'cmacs-lattice-more--connected)


;;;; What was not sent

(defun cmacs-lattice-more--held (account &optional room)
  "Return what ACCOUNT, in ROOM if given, did not send before it ended."
  (cl-remove-if-not
   (lambda (held) (or (null room) (equal room (cmacs-lattice--get 'room
                                                                  held))))
   (cmacs-lattice--get 'held (cmacs-lattice--state account))))

(defun cmacs-lattice-more--held-text (held)
  "Return the sentence about HELD."
  (let ((n (or (cmacs-lattice--get 'messages held) 0))
        (maybe (or (cmacs-lattice--get 'maybe_sent held) 0)))
    (concat (format (ngettext "%d message was not sent before lattice closed"
                              "%d messages were not sent before lattice closed"
                              n)
                    n)
            (if (> maybe 0)
                (format "; %d of them may have been sent already" maybe)
              ""))))

(defun cmacs-lattice-more--held-do (method text room account)
  "Do METHOD with what is held in ROOM of ACCOUNT, all rooms if nil.
Say TEXT when it is done."
  (cmacs-lattice-request
   method (append (list :account account) (and room (list :room room)))
   (cmacs-lattice--done text)))

(defun cmacs-lattice-held-send ()
  "Send what an earlier run of lattice did not send in the room here."
  (interactive)
  (pcase-let* ((`(,account . ,room) (cmacs-lattice-room--here))
               (held (car (or (cmacs-lattice-more--held account room)
                              (user-error "Nothing waits here")))))
    (when (yes-or-no-p (format "%s.  Send? "
                               (cmacs-lattice-more--held-text held)))
      (cmacs-lattice-more--held-do "held.send" "Sending" room account))))

(defun cmacs-lattice-held-discard ()
  "Drop what an earlier run of lattice did not send in the room here."
  (interactive)
  (pcase-let* ((`(,account . ,room) (cmacs-lattice-room--here))
               (held (car (or (cmacs-lattice-more--held account room)
                              (user-error "Nothing waits here")))))
    (when (yes-or-no-p (format "%s.  Drop them? "
                               (cmacs-lattice-more--held-text held)))
      (cmacs-lattice-more--held-do "held.discard" "Dropped" room account))))

(defun cmacs-lattice-held ()
  "Show the rooms with messages that were not sent before lattice ended."
  (interactive)
  (cmacs-lattice-page
   "not sent"
   (lambda ()
     (cmacs-lattice-page-heading "Not sent before lattice closed")
     (let* ((account cmacs-lattice-page-account)
            (rooms (cmacs-lattice-more--held account)))
       (unless rooms (cmacs-lattice-page-note "Nothing."))
       (dolist (held rooms)
         (let ((room (cmacs-lattice--get 'room held)))
           (cmacs-lattice-page-item
            (format "%s  %s"
                    (string-pad
                     (cmacs-lattice-room-name
                      (or (cmacs-lattice-room room account)
                          `((room_id . ,room))))
                     28)
                    (cmacs-lattice-more--held-text held))
            (lambda ()
              (cmacs-lattice-menu
               "These messages: "
               `(("Look at them"
                  . ,(lambda () (cmacs-lattice-open-room room account)))
                 ("Send them"
                  . ,(lambda () (cmacs-lattice-more--held-do
                                 "held.send" "Sending" room account)))
                 ("Drop them"
                  . ,(lambda ()
                       (when (yes-or-no-p "Drop them? ")
                         (cmacs-lattice-more--held-do
                          "held.discard" "Dropped" room account)))))))))))
     (cmacs-lattice-page-note
      "What may have been sent already would be there twice."))
   :events '(accounts)))


;;;; A text file, read here

(defconst cmacs-lattice-more--text-limit (* 2 1024 1024)
  "The largest file shown as text, in bytes.")

(defconst cmacs-lattice-more--text-modes
  '(("org" . org-mode) ("md" . text-mode) ("markdown" . text-mode)
    ("json" . js-json-mode) ("c" . c-mode) ("h" . c-mode) ("sh" . sh-mode)
    ("py" . python-mode) ("el" . emacs-lisp-mode) ("diff" . diff-mode)
    ("patch" . diff-mode))
  "Modes a stranger's file is shown in, by the ending of its name.
Only modes that colour: a file's local variables are never read.")

(defun cmacs-lattice-more--text-file-p (event)
  "Return non-nil when EVENT is a file that can be read as text."
  (and (equal (cmacs-lattice-chat--kind event) "file")
       (cmacs-lattice--get 'media_mxc event)
       (or (string-match-p "\\`\\(text/\\|application/\\(json\\|xml\\|x-sh\
\\|x-yaml\\|yaml\\|toml\\)\\)"
                           (or (cmacs-lattice--get 'media_mimetype event) ""))
           (string-match-p
            "\\.\\(org\\|md\\|markdown\\|txt\\|log\\|csv\\|json\\|ya?ml\\|\
toml\\|ini\\|conf\\|c\\|h\\|sh\\|py\\|el\\|hs\\|pl\\|diff\\|patch\\)\\'"
            (downcase (or (cmacs-lattice--get 'media_filename event)
                          (cmacs-lattice--get 'body event) ""))))))

(defun cmacs-lattice-chat-read-file ()
  "Read the text file of the message at point, or the newest one here."
  (interactive)
  (let* ((event (or (and-let* ((node (ewoc-locate cmacs-lattice-chat--ewoc
                                                  (point)))
                               (e (cmacs-lattice-row-event (ewoc-data node)))
                               ((< (point) cmacs-lattice-chat--input))
                               ((cmacs-lattice-more--text-file-p e)))
                      e)
                    (let ((node (ewoc-nth cmacs-lattice-chat--ewoc -1)))
                      (while (and node
                                  (not (cmacs-lattice-more--text-file-p
                                        (cmacs-lattice-row-event
                                         (ewoc-data node)))))
                        (setq node (ewoc-prev cmacs-lattice-chat--ewoc node)))
                      (and node (cmacs-lattice-row-event (ewoc-data node))))
                    (user-error "No text file here")))
         (name (cmacs-lattice--one-line
                (or (cmacs-lattice--get 'media_filename event)
                    (cmacs-lattice--get 'body event) "file"))))
    (when (> (or (cmacs-lattice--get 'media_size event) 0)
             cmacs-lattice-more--text-limit)
      (user-error "%s is too large to read here; C-c C-s saves it" name))
    (message "Loading %s..." name)
    (cmacs-lattice--fetch
     cmacs-lattice-chat--account (cmacs-lattice--get 'media_mxc event) nil
     (lambda (data why)
       (cond ((null data) (message "lattice: %s" why))
             ((> (length data) cmacs-lattice-more--text-limit)
              (message "lattice: %s is too large to read here" name))
             ((string-search "\0" data)
              (message "lattice: %s is no text" name))
             (t (cmacs-lattice--soon #'cmacs-lattice-more--show-text name
                                     data)))))))

(define-minor-mode cmacs-lattice-read-file-mode
  "A file somebody sent, shown and not saved."
  :keymap (define-keymap "q" #'kill-current-buffer))

(defun cmacs-lattice-more--show-text (name data)
  "Show DATA, the bytes of the file NAME, as text."
  (with-current-buffer (generate-new-buffer (format "*lattice: %s*" name))
    (insert (decode-coding-string data 'utf-8))
    (let ((enable-local-variables nil) (enable-local-eval nil)
          (enable-dir-local-variables nil)
          (mode (cdr (assoc (downcase (or (file-name-extension name) ""))
                            cmacs-lattice-more--text-modes))))
      (when (fboundp mode)
        (ignore-errors (delay-mode-hooks (funcall mode)))))
    (setq buffer-read-only t)
    (cmacs-lattice-read-file-mode 1)
    (goto-char (point-min))
    (pop-to-buffer (current-buffer))))


;;;; People

(defun cmacs-lattice-more--with-person (prompt account function)
  "Ask with PROMPT for somebody ACCOUNT knows, and give FUNCTION the id.
Anybody else can be named as well."
  (let ((ask (lambda (people)
               (let* ((names (mapcar
                              (lambda (member)
                                (cons (cmacs-lattice--get 'user_id member)
                                      (cmacs-lattice--one-line
                                       (or (cmacs-lattice--get 'display_name
                                                               member)
                                           ""))))
                              people))
                      (completion-extra-properties
                       (list :annotation-function
                             (lambda (id)
                               (concat "  " (cdr (assoc id names))))))
                      (user (string-trim (completing-read prompt names))))
                 (unless (string-empty-p user) (funcall function user))))))
    (cmacs-lattice-request
     "account.people" (list :account account)
     (lambda (result _error)
       ;; an older daemon does not know them: then the id is typed
       (cmacs-lattice--soon ask (cmacs-lattice--get 'people result))))))

(defun cmacs-lattice-direct-with ()
  "Start an encrypted direct chat with somebody you know."
  (interactive)
  (cmacs-lattice-more--with-person "Chat with: " (cmacs-lattice-account)
                                   #'cmacs-lattice-direct))

(defun cmacs-lattice-room-invite-person ()
  "Invite somebody you know to the room here."
  (interactive)
  (let ((here (cmacs-lattice-more--here)))
    (cmacs-lattice-more--with-person
     "Invite: " (plist-get here :account)
     (lambda (user)
       (cmacs-lattice-request
        "room.action" (append here (list :action "invite" :user_id user))
        (cmacs-lattice--done (format "Invited %s" user)))))))


;;;; Events

(defun cmacs-lattice-more--on-event (method params)
  "Take the event METHOD with PARAMS."
  (pcase method
    ("emotes.progress"
     (message "Emoji: %s of %s" (or (cmacs-lattice--get 'done params) 0)
              (or (cmacs-lattice--get 'total params) 0)))
    ("emotes.changed" (cmacs-lattice-more--forget-emoji))))

(add-hook 'cmacs-lattice-event-functions #'cmacs-lattice-more--on-event)

(provide 'cmacs-lattice-more)
;;; cmacs-lattice-more.el ends here
