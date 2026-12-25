;;; cmacs-lattice-call.el --- Calls and playback -*- lexical-binding: t; -*-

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

;; A call runs in the daemon: the microphone, the camera, the speakers
;; and the encryption are there.  This is its remote control and its
;; screen.  The daemon hangs up when nobody shows the call any more, so
;; closing the call's buffer leaves it.
;;
;; Pictures come as files the daemon writes, the next one only after this
;; client answered that it looked; the answer waits a little, which is
;; what keeps video from taking the editor's thread.
;;
;; Playing a file of a message is here as well: cmacs-audio and
;; cmacs-video do it, from a private copy.

;;; Code:

(require 'cmacs-lattice-page)
(require 'cmacs-lattice-chat)

(declare-function cmacs-lattice--frame "cmacs-lattice-defuns.c"
                  (handle path width height stride max-width))
(declare-function cmacs-audio-open-buffer "cmacs-audio" (path))
(declare-function cmacs-video-open-file "cmacs-video" (path))
(declare-function cmacs-gowl-bar-notify "cmacs-gowl-bar" (&rest args))

(defcustom cmacs-lattice-call-width 320
  "The width of a person's picture in a call, in pixels."
  :type 'integer :group 'cmacs-lattice)

(defcustom cmacs-lattice-call-rate 8
  "How many pictures a second are shown of each person in a call."
  :type 'integer :group 'cmacs-lattice)

(defvar cmacs-lattice-call--states (make-hash-table :test #'equal)
  "(ACCOUNT . ROOM) to what is known of its call.")
(defvar cmacs-lattice-call--frames (make-hash-table :test #'equal)
  "(ACCOUNT ROOM KEY SCREEN) to the picture shown last.")

(defun cmacs-lattice-call--state (account room)
  "Return what is known of the call in ROOM of ACCOUNT."
  (gethash (cons account room) cmacs-lattice-call--states))

(defun cmacs-lattice-call--joined-p (call)
  "Return non-nil when this account is in CALL."
  (member (cmacs-lattice--get 'state call)
          '("connecting" "connected" "reconnecting")))

(defun cmacs-lattice-call--do (room method &rest plist)
  "Ask call.METHOD with PLIST about the call in ROOM of this page."
  (cmacs-lattice-request
   (concat "call." method)
   (append (list :account cmacs-lattice-page-account :room room) plist)
   (cmacs-lattice--done nil)))

(defun cmacs-lattice-call-join (room account video &optional plist)
  "Join the call in ROOM of ACCOUNT, with the camera if VIDEO.
PLIST is what the user agreed to so far."
  (cmacs-lattice-request
   "call.join" (append (list :account account :room room
                             :intent (if video "video" "audio")
                             :camera (and video t) :media t)
                       plist)
   (lambda (_result error)
     (cond
      ((null error) nil)
      ;; what to ask is in the state, which came before this answer
      ((eql (plist-get error :code) cmacs-lattice--needs-confirmation)
       (cmacs-lattice--soon
        (lambda ()
          (let ((server (cmacs-lattice--get
                         'server (cmacs-lattice-call--state account room)))
                (why (cmacs-lattice--one-line (plist-get error :message))))
            (when (yes-or-no-p (concat why "  Go on? "))
              (cmacs-lattice-call-join
               room account video
               (append (if (and server (not (plist-get plist :server)))
                           (list :server server)
                         (list :unencrypted t))
                       plist)))))))
      (t (message "lattice: %s" (plist-get error :message)))))))

(defun cmacs-lattice-call--devices (room)
  "Choose the microphone or camera for the call in ROOM."
  (let ((account cmacs-lattice-page-account))
    (cmacs-lattice-request
     "call.devices" (list :account account :room room)
     (lambda (result error)
       (if error (message "lattice: %s" (plist-get error :message))
         (cmacs-lattice--soon
          (lambda ()
            (let ((counts (list (cons "microphone" -1) (cons "camera" -1)))
                  (choices nil))
              (dolist (device (cmacs-lattice--get 'devices result))
                (let* ((kind (or (cmacs-lattice--get 'kind device)
                                 "microphone"))
                       (name (cmacs-lattice--get 'name device))
                       (index (cl-incf (cdr (assoc kind counts)))))
                  (push (cons (format "%s: %s%s" kind
                                      (cmacs-lattice--one-line name)
                                      (if (cmacs-lattice--get 'selected
                                                              device)
                                          " (in use)" ""))
                              (lambda ()
                                (cmacs-lattice-request
                                 "call.select_device"
                                 (list :account account :room room :kind kind
                                       :index index :name name)
                                 (cmacs-lattice--done "Changed"))))
                        choices)))
              (if choices (cmacs-lattice-menu "Use: " (nreverse choices))
                (message "No devices"))))))))))

(defun cmacs-lattice-call--draw (account room)
  "Draw the call in ROOM of ACCOUNT."
  (let* ((call (cmacs-lattice-call--state account room))
         (state (or (cmacs-lattice--get 'state call) "idle"))
         (joined (cmacs-lattice-call--joined-p call))
         (toggle (lambda (label key method member)
                   (let ((on (cmacs-lattice--get key call)))
                     (cmacs-lattice-page-button
                      (format "%s: %s" label (if on "on" "off"))
                      (lambda () (cmacs-lattice-call--do
                                  room method member (not on))))))))
    (cmacs-lattice-page-heading
     (format "Call: %s" (cmacs-lattice-room-name
                         (or (cmacs-lattice-room room account)
                             `((room_id . ,room))))))
    (cmacs-lattice-page-note
     (concat state
             (cond ((not joined) "")
                   ((cmacs-lattice--get 'encrypted call) ", encrypted")
                   (t ", NOT encrypted"))
             (if (cmacs-lattice--get 'recording call) ", recording" "")))
    (dolist (key '(error unavailable))
      (when-let* ((why (cmacs-lattice--get key call)))
        (insert "  " (propertize (cmacs-lattice--one-line why) 'face 'error)
                "\n")))
    (insert "\n")
    (cond
     (joined
      (cmacs-lattice-page-button "Hang up"
                                 (lambda () (cmacs-lattice-call--do
                                             room "leave")))
      (cmacs-lattice-page-button
       (format "Microphone: %s" (if (cmacs-lattice--get 'muted call) "muted"
                                  "on"))
       (lambda () (cmacs-lattice-call--do
                   room "mute" :muted (not (cmacs-lattice--get 'muted
                                                               call)))))
      (funcall toggle "Camera" 'camera "camera" :on)
      (funcall toggle "Screen sharing" 'screen "screen" :on)
      (cmacs-lattice-page-button
       (if (cmacs-lattice--get 'recording call) "Stop recording" "Record")
       (lambda ()
         (if (cmacs-lattice--get 'recording call)
             (cmacs-lattice-call--do room "record_stop")
           (when (yes-or-no-p "Record this call?  Tell the others. ")
             (cmacs-lattice-call--do room "record")))))
      (cmacs-lattice-page-button "Choose the microphone or camera"
                                 (lambda () (cmacs-lattice-call--devices
                                             room))))
     (t
      (cmacs-lattice-page-button
       (if (cmacs-lattice--get 'ringing call) "Answer" "Join")
       (lambda () (cmacs-lattice-call-join room account nil)))
      (cmacs-lattice-page-button
       (if (cmacs-lattice--get 'ringing call) "Answer with the camera"
         "Join with the camera")
       (lambda () (cmacs-lattice-call-join room account t)))
      (when (cmacs-lattice--get 'ringing call)
        (cmacs-lattice-page-button "Decline"
                                   (lambda () (cmacs-lattice-call--do
                                               room "decline"))))))
    (when-let* ((people (cmacs-lattice--get 'participants call)))
      (cmacs-lattice-page-heading (format "People (%d)" (length people)))
      (dolist (person people)
        (let ((key (cmacs-lattice--get 'key person)))
          (cmacs-lattice-page-item
           (concat
            (if (cmacs-lattice--get 'speaking person)
                (propertize "● " 'face 'success) "  ")
            (cmacs-lattice--one-line (or (cmacs-lattice--get 'name person)
                                         (cmacs-lattice--get 'user_id person)))
            (propertize
             (concat (if (cmacs-lattice--get 'local person) "  you" "")
                     (if (cmacs-lattice--get 'audio_muted person) "  muted"
                       "")
                     (if (cmacs-lattice--get 'encrypted person) ""
                       "  not encrypted")
                     (if (equal (cmacs-lattice--get 'trust person)
                                "unverified")
                         "  unverified" ""))
             'face 'cmacs-lattice-dim)))
          (dolist (screen '(nil t))
            (when-let* ((picture (gethash (list account room key screen)
                                          cmacs-lattice-call--frames)))
              (insert "    ")
              (insert-image picture (if screen "[screen]" "[picture]"))
              (insert "\n"))))))))

(defun cmacs-lattice-call--buffer-name (account room)
  "Return the name of the page of the call in ROOM of ACCOUNT."
  (format "call %s" (cmacs-lattice-room-name
                     (or (cmacs-lattice-room room account)
                         `((room_id . ,room))))))

(defun cmacs-lattice-call (&optional room account)
  "Show the call in ROOM of ACCOUNT, by default the room here."
  (interactive)
  (unless room
    (unless (derived-mode-p 'cmacs-lattice-chat-mode)
      (user-error "Open the room first"))
    (setq room cmacs-lattice-chat--room account cmacs-lattice-chat--account))
  (let ((buffer
         (cmacs-lattice-page
          (cmacs-lattice-call--buffer-name account room)
          (lambda () (cmacs-lattice-call--draw account room))
          :account account :events '("call.state" "call.incoming")
          :open (lambda () (cmacs-lattice-call--do room "open"))
          :show #'pop-to-buffer)))
    (with-current-buffer buffer
      (add-hook 'kill-buffer-query-functions
                (lambda ()
                  (or (not (cmacs-lattice-call--joined-p
                            (cmacs-lattice-call--state account room)))
                      (yes-or-no-p "Leave the call? ")))
                nil t)
      (add-hook 'kill-buffer-hook
                (lambda ()
                  (when (and (cmacs-lattice-connected-p)
                             (cmacs-lattice-call--joined-p
                              (cmacs-lattice-call--state account room)))
                    (cmacs-lattice-request
                     "call.leave" (list :account account :room room)
                     #'ignore)))
                nil t))
    buffer))

(defun cmacs-lattice-call--on-event (method params)
  "Follow the calls: METHOD with PARAMS."
  (let* ((account (cmacs-lattice--get 'account params))
         (room (cmacs-lattice--get 'room params))
         (call (cmacs-lattice--get 'call params)))
    (pcase method
      ((or "call.state" "call.incoming")
       (puthash (cons account room) call cmacs-lattice-call--states)
       (unless (cmacs-lattice-call--joined-p call)
         (maphash (lambda (key _picture)
                    (when (and (equal (nth 0 key) account)
                               (equal (nth 1 key) room))
                      (remhash key cmacs-lattice-call--frames)))
                  cmacs-lattice-call--frames))
       (when (equal method "call.incoming")
         (cmacs-lattice--soon #'cmacs-lattice-call--ring account room)))
      ("call.recorded"
       (message "lattice: %s"
                (or (cmacs-lattice--get 'error params)
                    (format "the recording is in %s"
                            (or (cmacs-lattice--get 'dir params)
                                (cmacs-lattice--get 'path params)))))))))

;; before the pages draw, which hang on the same hook
(add-hook 'cmacs-lattice-event-functions #'cmacs-lattice-call--on-event -50)

(defun cmacs-lattice-call--ring (account room)
  "Show who calls in ROOM of ACCOUNT, without taking the keyboard."
  (let* ((name "incoming call")
         (call (cmacs-lattice-call--state account room))
         (who (cmacs-lattice--one-line
               (or (cmacs-lattice--get 'caller_name call)
                   (cmacs-lattice--get 'caller_id call)))))
    (when (cmacs-lattice--get 'ringing call)
      (message "lattice: %s calls" who)
      (cmacs-lattice-page
       name
       (lambda ()
         (let ((call (cmacs-lattice-call--state account room))
               (quit (lambda () (quit-windows-on "*lattice incoming call*"
                                                 t))))
           (cmacs-lattice-page-heading (format "%s calls" who))
           (cmacs-lattice-page-note
            (cmacs-lattice-room-name (or (cmacs-lattice-room room account)
                                         `((room_id . ,room)))))
           (if (not (cmacs-lattice--get 'ringing call))
               (cmacs-lattice-page-note "It stopped ringing.")
             (dolist (video '(nil t))
               (cmacs-lattice-page-button
                (if video "Answer with the camera" "Answer")
                (lambda ()
                  (funcall quit)
                  (cmacs-lattice-call room account)
                  (cmacs-lattice-call-join room account video))))
             (cmacs-lattice-page-button
              "Decline"
              (lambda ()
                (cmacs-lattice-request
                 "call.decline" (list :account account :room room)
                 (cmacs-lattice--done nil))
                (funcall quit))))))
       :account account :events '("call.state")
       :show (lambda (buffer)
               (display-buffer buffer '(display-buffer-at-bottom
                                        (window-height . 8))))))))

(defun cmacs-lattice-call--banner ()
  "Return what the header line of this room says of its call, or nil."
  (when-let* ((call (cmacs-lattice-call--state cmacs-lattice-chat--account
                                               cmacs-lattice-chat--room)))
    (let ((people (length (cmacs-lattice--get 'participants call))))
      (cond ((cmacs-lattice-call--joined-p call) "In the call")
            ((cmacs-lattice--get 'ringing call) "Ringing")
            ((> people 0) (format "Call: %d there" people))))))

(add-hook 'cmacs-lattice-chat-banner-functions #'cmacs-lattice-call--banner)

(defun cmacs-lattice-answer ()
  "Show the call that rings."
  (interactive)
  (let ((found nil))
    (maphash (lambda (key call)
               (when (cmacs-lattice--get 'ringing call) (setq found key)))
             cmacs-lattice-call--states)
    (unless found (user-error "Nobody calls"))
    (cmacs-lattice-call (cdr found) (car found))))

(defun cmacs-lattice-call--frame (params looked)
  "Show the picture PARAMS names; call LOOKED when the next may come."
  (let* ((account (cmacs-lattice--get 'account params))
         (room (cmacs-lattice--get 'room params))
         (screen (and (cmacs-lattice--get 'screen params) t))
         (key (list account room (cmacs-lattice--get 'key params) screen))
         (path (cmacs-lattice--get 'path params))
         (buffer (get-buffer (format "*lattice %s*"
                                     (cmacs-lattice-call--buffer-name
                                      account room))))
         (seen (and buffer (get-buffer-window buffer 'visible)))
         (data (and path seen (display-graphic-p)
                    (cmacs-lattice--frame
                     cmacs-lattice--handle path
                     (or (cmacs-lattice--get 'width params) 0)
                     (or (cmacs-lattice--get 'height params) 0)
                     (or (cmacs-lattice--get 'stride params) 0)
                     (* (if screen 2 1) cmacs-lattice-call-width)))))
    (cond
     ((null path) (remhash key cmacs-lattice-call--frames))
     (data
      (when-let* ((old (gethash key cmacs-lattice-call--frames)))
        (image-flush old t))
      (puthash key (create-image data 'pbm t) cmacs-lattice-call--frames)))
    (when (and buffer (or data (null path)))
      (cmacs-lattice-page--later buffer))
    ;; hidden, the pictures still have to be taken, but slowly
    (run-at-time (if seen (/ 1.0 (max 1 cmacs-lattice-call-rate)) 1)
                 nil looked)))

(setq cmacs-lattice-frame-function #'cmacs-lattice-call--frame)

;;;; Playing and looking

(defun cmacs-lattice-chat-play ()
  "Play or show the file of the message at point."
  (interactive)
  (let* ((event (cmacs-lattice-chat--at-point))
         (kind (cmacs-lattice-chat--kind event))
         (mxc (or (cmacs-lattice--get 'media_mxc event)
                  (user-error "This message has no file"))))
    (unless (member kind '("image" "sticker" "audio" "video"))
      (user-error "This cannot be shown; C-c C-s saves it"))
    (message "Loading...")
    (cmacs-lattice--fetch
     cmacs-lattice-chat--account mxc nil
     (lambda (data type)
       (if (null data) (message "lattice: %s" type)
         (cmacs-lattice--soon #'cmacs-lattice-call--show kind data type))))))

(defun cmacs-lattice-call--show (kind data type)
  "Show DATA, a file of TYPE that is KIND."
  (if (member kind '("image" "sticker"))
      (let ((format (cdr (assoc type cmacs-lattice-chat--image-types))))
        (unless format (user-error "A picture of the kind %s is not shown"
                                   (cmacs-lattice--one-line type)))
        (with-current-buffer (get-buffer-create "*lattice picture*")
          (let ((inhibit-read-only t) (image (create-image data format t)))
            (erase-buffer)
            (insert-image image)
            (special-mode)
            (when (image-multi-frame-p image) (image-animate image nil t))
            (goto-char (point-min)))
          (pop-to-buffer (current-buffer))
          (message "+ and - zoom, q closes")))
    (let ((file (make-temp-file
                 (expand-file-name "play-"
                                   (cmacs-lattice-chat--scratch-directory))
                 nil (cond ((equal kind "video") ".mp4")
                           ((string-search "ogg" (or type "")) ".ogg")
                           (t ".m4a"))))
          (coding-system-for-write 'binary))
      (write-region data nil file nil 'quiet)
      (cond
       ((and (equal kind "video") (fboundp 'cmacs-video-open-file))
        (cmacs-video-open-file file))
       ((and (equal kind "audio") (require 'cmacs-audio nil t)
             (fboundp 'cmacs-audio-open-buffer))
        (cmacs-audio-open-buffer file))
       (t (user-error "This cmacs was built without audio or video"))))))

(provide 'cmacs-lattice-call)
;;; cmacs-lattice-call.el ends here
