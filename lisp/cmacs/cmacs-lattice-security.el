;;; cmacs-lattice-security.el --- Trust and keys -*- lexical-binding: t; -*-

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

;; `M-x cmacs-lattice-security': the sessions, verifying them and other
;; people, recovery and the key backup.  Every check is the daemon's;
;; this shows its state and passes on what the user decided.
;;
;; Two secrets pass through, once each: the recovery key or passphrase
;; the user types, and the new recovery key, which is shown in a buffer
;; that is wiped when it is closed.  Neither is a message, a kill or a
;; command argument unless the user copies it.

;;; Code:

(require 'cmacs-lattice-page)

(defconst cmacs-lattice-security--emoji
  [("🐶" . "Dog") ("🐱" . "Cat") ("🦁" . "Lion") ("🐎" . "Horse")
   ("🦄" . "Unicorn") ("🐷" . "Pig") ("🐘" . "Elephant") ("🐰" . "Rabbit")
   ("🐼" . "Panda") ("🐓" . "Rooster") ("🐧" . "Penguin") ("🐢" . "Turtle")
   ("🐟" . "Fish") ("🐙" . "Octopus") ("🦋" . "Butterfly") ("🌷" . "Flower")
   ("🌳" . "Tree") ("🌵" . "Cactus") ("🍄" . "Mushroom") ("🌏" . "Globe")
   ("🌙" . "Moon") ("☁️" . "Cloud") ("🔥" . "Fire") ("🍌" . "Banana")
   ("🍎" . "Apple") ("🍓" . "Strawberry") ("🌽" . "Corn") ("🍕" . "Pizza")
   ("🎂" . "Cake") ("❤️" . "Heart") ("😀" . "Smiley") ("🤖" . "Robot")
   ("🎩" . "Hat") ("👓" . "Glasses") ("🔧" . "Spanner") ("🎅" . "Santa")
   ("👍" . "Thumbs Up") ("☂️" . "Umbrella") ("⌛" . "Hourglass")
   ("⏰" . "Clock") ("🎁" . "Gift") ("💡" . "Light Bulb") ("📕" . "Book")
   ("✏️" . "Pencil") ("📎" . "Paperclip") ("✂️" . "Scissors")
   ("🔒" . "Lock") ("🔑" . "Key") ("🔨" . "Hammer") ("☎️" . "Telephone")
   ("🏁" . "Flag") ("🚂" . "Train") ("🚲" . "Bicycle") ("✈️" . "Aeroplane")
   ("🚀" . "Rocket") ("🏆" . "Trophy") ("⚽" . "Ball") ("🎸" . "Guitar")
   ("🎺" . "Trumpet") ("🔔" . "Bell") ("⚓" . "Anchor")
   ("🎧" . "Headphones") ("📁" . "Folder") ("📌" . "Pin")]
  "The emoji of the Matrix specification, in its order.")

(defvar cmacs-lattice-security--sessions (make-hash-table :test #'equal)
  "The verifications under way: (ACCOUNT . ID) to what is known.")

(defun cmacs-lattice-security--state ()
  "Return the security state of this page's account."
  (cmacs-lattice--get 'security
                      (cmacs-lattice--state cmacs-lattice-page-account)))

;;;; Verifying

(defun cmacs-lattice-security--act (id action &optional payload)
  "Do ACTION, with PAYLOAD, in the verification ID of this page."
  (cmacs-lattice-request
   "security.session" (list :account cmacs-lattice-page-account
                            :id id :action action :payload payload)))

(defun cmacs-lattice-security--draw-verification (id)
  "Draw the verification ID."
  (let* ((v (gethash (cons cmacs-lattice-page-account id)
                     cmacs-lattice-security--sessions))
         (state (or (cmacs-lattice--get 'state v) "requested"))
         (who (or (cmacs-lattice--get 'name v)
                  (cmacs-lattice--get 'user_id v) "?"))
         (emoji (cmacs-lattice--get 'emoji v))
         (act (lambda (action) (lambda () (cmacs-lattice-security--act
                                           id action)))))
    (cmacs-lattice-page-heading "Verification")
    (cmacs-lattice-page-field "With" (cmacs-lattice--one-line who))
    (cmacs-lattice-page-field "User" (cmacs-lattice--get 'user_id v))
    (when-let* ((device (cmacs-lattice--get 'device_id v)))
      (cmacs-lattice-page-field "Session" device))
    (insert "\n")
    (pcase state
      ("requested"
       (if (cmacs-lattice--get 'incoming v)
           (progn
             (cmacs-lattice-page-note "They ask you to verify each other.")
             (cmacs-lattice-page-button "Accept" (funcall act "accept")))
         (cmacs-lattice-page-note "Waiting for the other side to accept.")))
      ((or "ready" "started")
       (cmacs-lattice-page-button "Compare emoji" (funcall act "start_sas"))
       (when-let* ((qr (cmacs-lattice--get 'qr v)))
         (cmacs-lattice-page-button
          "Show a QR code for the other side to scan"
          (lambda () (cmacs-lattice-security--show-qr qr))))
       (when (cmacs-lattice--get 'can_scan v)
         (cmacs-lattice-page-button
          "Read the other side's QR code from a picture"
          (lambda ()
            (cmacs-lattice-security--act
             id "scan_qr" (cmacs-lattice-read-qr-file))))))
      ("keys-exchanged"
       (if (null emoji)
           (cmacs-lattice-page-note "Exchanging keys.")
         (cmacs-lattice-page-note
          "Compare these with the other side, over a call or in person:")
         (insert "\n")
         (dolist (index emoji)
           (let ((pair (aref cmacs-lattice-security--emoji
                             (logand index 63))))
             (insert "    " (car pair) "  " (cdr pair) "\n")))
         (insert "\n")
         (cmacs-lattice-page-field
          "Or the numbers" (mapconcat #'number-to-string
                                      (cmacs-lattice--get 'decimals v) "  "))
         (insert "\n")
         (cmacs-lattice-page-button "They match" (funcall act "confirm"))
         (cmacs-lattice-page-button "They do NOT match"
                                    (funcall act "mismatch"))))
      ("reciprocated"
       (cmacs-lattice-page-note "The other side scanned your code.")
       (cmacs-lattice-page-button "Their screen says that it worked"
                                  (funcall act "confirm_reciprocation")))
      ("confirmed" (cmacs-lattice-page-note "Waiting for the other side."))
      ("done" (insert "  " (propertize "Verified." 'face 'success) "\n")
       (when (cmacs-lattice--get 'local_only v)
         (cmacs-lattice-page-note
          "Only on this device: cross-signing is not set up here.")))
      ("cancelled"
       (insert "  " (propertize
                     (concat "Cancelled"
                             (if-let* ((why (cmacs-lattice--get
                                             'cancel_reason v)))
                                 (concat ": " (cmacs-lattice--one-line why))
                               ""))
                     'face 'error)
               "\n")))
    (unless (member state '("done" "cancelled"))
      (insert "\n")
      (cmacs-lattice-page-button "Cancel" (funcall act "cancel")))))

(defun cmacs-lattice-security--open-verification (account id)
  "Show the verification ID of ACCOUNT."
  (cmacs-lattice-page (format "verification %s" id)
                      (lambda () (cmacs-lattice-security--draw-verification id))
                      :account account :events '("security.session")
                      :show #'pop-to-buffer))

(defun cmacs-lattice-security--on-event (method params)
  "Follow the verifications: METHOD with PARAMS."
  (pcase method
    ("security.session"
     (let* ((account (cmacs-lattice--get 'account params))
            (v (cmacs-lattice--get 'session params))
            (id (cmacs-lattice--get 'id v))
            (key (cons account id))
            (new (not (gethash key cmacs-lattice-security--sessions))))
       (puthash key v cmacs-lattice-security--sessions)
       (when (and new (cmacs-lattice--get 'incoming v)
                  (equal (or (cmacs-lattice--get 'state v) "requested")
                         "requested"))
         (message "lattice: %s asks to verify (M-x \
cmacs-lattice-verifications)"
                  (cmacs-lattice--one-line
                   (or (cmacs-lattice--get 'name v)
                       (cmacs-lattice--get 'user_id v)))))))
    ("security.identity_changed"
     (message "lattice: the identity of %s changed%s"
              (cmacs-lattice--get 'user_id params)
              (if (cmacs-lattice--get 'was_verified params)
                  "; you had verified them" "")))))

(add-hook 'cmacs-lattice-event-functions #'cmacs-lattice-security--on-event)

(defun cmacs-lattice-verifications ()
  "Show a verification that is under way."
  (interactive)
  (let (choices)
    (dolist (account cmacs-lattice--accounts)
      (dolist (v (cmacs-lattice--get 'verifications (cdr account)))
        (puthash (cons (car account) (cmacs-lattice--get 'id v)) v
                 cmacs-lattice-security--sessions)))
    (maphash (lambda (key v)
               (unless (member (cmacs-lattice--get 'state v)
                               '("done" "cancelled"))
                 (push (cons (format "%s (%s) %s"
                                     (cmacs-lattice--one-line
                                      (or (cmacs-lattice--get 'name v)
                                          (cmacs-lattice--get 'user_id v)))
                                     (or (cmacs-lattice--get 'state v)
                                         "requested")
                                     (cdr key))
                             key)
                       choices)))
             cmacs-lattice-security--sessions)
    (unless choices (user-error "No verification is under way"))
    (let ((key (if (cdr choices)
                   (cdr (assoc (completing-read "Verification: " choices nil t)
                               choices))
                 (cdar choices))))
      (cmacs-lattice-security--open-verification (car key) (cdr key)))))

(defun cmacs-lattice-security-verify (account user &optional device room)
  "Verify USER for ACCOUNT: the session DEVICE, or the person in ROOM."
  (let ((id (cmacs-lattice--id)))
    (puthash (cons account id)
             `((id . ,id) (user_id . ,user) (device_id . ,device))
             cmacs-lattice-security--sessions)
    (cmacs-lattice-request
     "security.verify" (list :account account :id id :user_id user
                             :device_id device :room room)
     (lambda (_result error)
       (when error (message "lattice: %s" (plist-get error :message)))))
    (cmacs-lattice-security--open-verification account id)))

;;;; QR codes

(defun cmacs-lattice-qr-image (modules width)
  "Return the picture of a QR code: MODULES, a byte each, WIDTH a side."
  (let* ((quiet 4) (side (+ width (* 2 quiet)))
         (rows (make-string side ?0)) (out nil))
    (dotimes (_ quiet) (push rows out))
    (dotimes (y width)
      (let ((row (make-string side ?0)))
        (dotimes (x width)
          (unless (= 0 (logand 1 (aref modules (+ x (* y width)))))
            (aset row (+ x quiet) ?1)))
        (push row out)))
    (dotimes (_ quiet) (push rows out))
    (create-image (concat (format "P1\n%d %d\n" side side)
                          (mapconcat #'identity (nreverse out) "\n") "\n")
                  'pbm t :scale (max 3 (/ 320 side)) :foreground "black"
                  :background "white" :smoothing nil)))

(defun cmacs-lattice-security--show-qr (payload)
  "Show PAYLOAD, base64, as a QR code for the other side to scan."
  (unless (display-graphic-p) (user-error "This frame shows no pictures"))
  (cmacs-lattice-page
   "QR"
   (lambda ()
     (cmacs-lattice-page-heading "Scan this with the other side")
     (if-let* ((code (cmacs-lattice-page-get :code)))
         (insert-image (cmacs-lattice-qr-image
                        (base64-decode-string (cmacs-lattice--get 'modules
                                                                  code))
                        (cmacs-lattice--get 'width code)))
       (cmacs-lattice-page-note "Drawing it."))
     (insert "\n\n  q closes it.\n"))
   :open (lambda () (cmacs-lattice-page-ask :code "text.qr" :payload payload))
   :show #'pop-to-buffer))

(declare-function cmacs-camera-available-p "cmacs-camera" ())
(declare-function cmacs-camera-open-p "cmacs-camera" ())
(declare-function cmacs-camera-start "cmacs-camera" (&optional device))
(declare-function cmacs-camera-stop "cmacs-camera" ())
(declare-function cmacs-camera-frame-ppm "cmacs-camera-defuns.c"
                  (&optional width))

(defun cmacs-lattice-security--scan (data)
  "Return what the QR code in DATA, a picture's bytes, says, or nil.
In base64, and waits for the daemon, a second at most."
  (let ((answer 'none) (until (+ (float-time) 1)))
    (cmacs-lattice-request
     "text.scan" (list :data (base64-encode-string data t))
     (lambda (result _error)
       (setq answer (cmacs-lattice--get 'payload result))))
    (while (and (eq answer 'none) (< (float-time) until))
      (accept-process-output nil 0.02))
    (and (stringp answer) answer)))

(defun cmacs-lattice-security--scan-camera ()
  "Hold a QR code before the camera; return what it says, in base64.
The pictures stay in memory, and the camera closes when it is read or
after half a minute."
  (let ((mine (not (cmacs-camera-open-p))) (found nil)
        (until (+ (float-time) 30)))
    (when mine (cmacs-camera-start))
    (unwind-protect
        (while (and (null found) (< (float-time) until))
          (message "Hold the code before the camera (C-g stops)")
          (sit-for 0.3)
          (when-let* ((picture (cmacs-camera-frame-ppm 800)))
            (setq found (cmacs-lattice-security--scan picture))))
      (when mine (cmacs-camera-stop)))
    (or found (user-error "No code was seen"))))

(defun cmacs-lattice-read-qr-file ()
  "Read a QR code with the camera or from a picture; return it in base64."
  (if (and (require 'cmacs-camera nil t) (cmacs-camera-available-p)
           (y-or-n-p "Read it with the camera (else from a picture)? "))
      (cmacs-lattice-security--scan-camera)
    (let ((file (expand-file-name (read-file-name "Picture of the code: "
                                                  nil nil t))))
      (or (cmacs-lattice-security--scan
           (with-temp-buffer
             (set-buffer-multibyte nil)
             (insert-file-contents-literally file)
             (buffer-string)))
          (user-error "No QR code in %s" file)))))

;;;; Recovery

(defun cmacs-lattice-security--show-key (key)
  "Show KEY, the new recovery key, in a buffer that is wiped when closed."
  (let ((buffer (generate-new-buffer "*lattice recovery key*")))
    (with-current-buffer buffer
      (insert "Your recovery key:\n\n    " key "\n\n"
              "It opens your encrypted history when every session is lost.\n"
              "It is shown once.  Write it down or put it into a password\n"
              "manager.  w copies it, and q wipes and closes this buffer.\n")
      (special-mode)
      (setq buffer-undo-list t)
      (add-hook 'kill-buffer-hook
                (lambda () (let ((inhibit-read-only t)) (erase-buffer))) nil t)
      (let ((map (make-sparse-keymap)))
        (set-keymap-parent map special-mode-map)
        (define-key map "w" (lambda () (interactive)
                              (kill-new key)
                              (message "Copied; it is in the kill ring now")))
        (define-key map "q" (lambda () (interactive)
                              (clear-string key)
                              (kill-buffer buffer)
                              (message "Wiped")))
        (use-local-map map)
        (when (fboundp 'evil-local-set-key)
          (evil-local-set-key 'normal "w" (lookup-key map "w"))
          (evil-local-set-key 'normal "q" (lookup-key map "q")))))
    (pop-to-buffer buffer)))

(declare-function evil-local-set-key "evil-core" (state key def))

(defun cmacs-lattice-security--setup (reset)
  "Make a recovery key; with RESET instead of the one there is."
  (when (or (not reset)
            (yes-or-no-p "Make new recovery and signing keys?  The old key \
stops working, and people who verified you are told.  "))
    (let ((account cmacs-lattice-page-account)
          (secret (cmacs-lattice-read-secret
                   "A passphrase as well (empty: only the key): " t)))
      (cmacs-lattice-request
       "security.setup_recovery"
       (list :account account :secret secret :reset (and reset t))
       (lambda (result error)
         (if error (message "lattice: %s" (plist-get error :message))
           (cmacs-lattice--soon #'cmacs-lattice-security--show-key
                                (cmacs-lattice--get 'recovery_key result)))))
      (when secret (clear-string secret)))))

(defun cmacs-lattice-security--key-p (secret)
  "Return non-nil when SECRET looks like a recovery key, not a passphrase."
  (let ((case-fold-search nil)
        (tight (replace-regexp-in-string "[[:space:]]" "" secret)))
    (and (>= (length tight) 44)
         (string-match-p "\\`E[1-9A-HJ-NP-Za-km-z]+\\'" tight))))

(defun cmacs-lattice-security--with-secret (method text)
  "Ask for the recovery key and give it to METHOD; say TEXT when done."
  (when-let* ((secret (cmacs-lattice-read-secret
                       "Recovery key or passphrase: ")))
    (cmacs-lattice-page-do
     method text :secret secret
     :passphrase (unless (cmacs-lattice-security--key-p secret) t))
    (clear-string secret)))

;;;; The page

(defun cmacs-lattice-security--device-menu (user device)
  "Ask what to do with DEVICE, a session of USER."
  (let* ((id (cmacs-lattice--get 'device_id device))
         (account cmacs-lattice-page-account)
         (own (equal user account))
         (blocked (cmacs-lattice--get 'blocked device)))
    (cmacs-lattice-menu
     (format "%s: " (or (cmacs-lattice--get 'name device) id))
     (list
      (unless (cmacs-lattice--get 'current device)
        (cons "Verify" (lambda () (cmacs-lattice-security-verify
                                   account user id))))
      (unless (cmacs-lattice--get 'current device)
        (cons "Verify by its fingerprint"
              (lambda ()
                (cmacs-lattice-page-do
                 "security.verify_manually" "Verified" :user_id user
                 :device_id id :fingerprint
                 (read-string "The fingerprint the other screen shows: ")))))
      (unless (cmacs-lattice--get 'current device)
        (cons (if blocked "Unblock" "Block: send it no keys")
              (lambda ()
                (cmacs-lattice-page-do
                 "security.block_device" (if blocked "Unblocked" "Blocked")
                 :user_id user :device_id id :blocked (not blocked)))))
      (when own
        (cons "Rename"
              (lambda ()
                (cmacs-lattice-page-do
                 "security.rename_device" "Renamed" :device_id id
                 :name (read-string "Name: "
                                    (cmacs-lattice--get 'name device))))))
      (when (and own (not (cmacs-lattice--get 'current device)))
        (cons "Sign it out"
              (lambda ()
                (when (yes-or-no-p (format "Sign out %s? "
                                           (or (cmacs-lattice--get
                                                'name device) id)))
                  (cmacs-lattice-page-do "security.delete_device"
                                         "Signed out" :device_id id)))))))))

(defun cmacs-lattice-security--draw-devices (user devices)
  "Draw DEVICES of USER."
  (dolist (device devices)
    (cmacs-lattice-page-item
     (concat
      (cond ((cmacs-lattice--get 'blocked device)
             (propertize "✗ " 'face 'error))
            ((or (cmacs-lattice--get 'verified device)
                 (cmacs-lattice--get 'locally_verified device))
             (propertize "✓ " 'face 'success))
            (t (propertize "? " 'face 'warning)))
      (string-pad (truncate-string-to-width
                   (cmacs-lattice--one-line
                    (or (cmacs-lattice--get 'name device) "Unnamed"))
                   34 nil nil "…")
                  35)
      (string-pad (cmacs-lattice--get 'device_id device) 12)
      (propertize
       (concat (cmacs-lattice-rooms--time (cmacs-lattice--get 'last_seen
                                                              device))
               (if (cmacs-lattice--get 'current device) "  this session" ""))
       'face 'cmacs-lattice-dim))
     (lambda () (cmacs-lattice-security--device-menu user device)))))

(defun cmacs-lattice-security--draw ()
  "Draw the page."
  (let* ((s (cmacs-lattice-security--state))
         (crossed (cmacs-lattice--get 'cross_signing s))
         (backup (cmacs-lattice--get 'key_backup s)))
    (cmacs-lattice-page-heading "Security")
    (cmacs-lattice-page-field "Account" cmacs-lattice-page-account)
    (cmacs-lattice-page-field "Session" (cmacs-lattice--get 'device_id s))
    (cmacs-lattice-page-field "Fingerprint"
                              (cmacs-lattice--get 'fingerprint s))
    (cmacs-lattice-page-field "Encryption"
                              (or (cmacs-lattice--get 'crypto_error s)
                                  (cmacs-lattice--get 'crypto s)))
    (cmacs-lattice-page-field "Identity" crossed)
    (cmacs-lattice-page-field "Key backup" backup)
    (when-let* ((status (cmacs-lattice--get 'status s)))
      (cmacs-lattice-page-field "Now" (cmacs-lattice--one-line status)))
    (cmacs-lattice-page-heading "Recovery")
    (cond
     ;; until then nobody knows whether there is a recovery already
     ((or (not (equal (cmacs-lattice--get 'crypto s) "ready"))
          (member crossed '(nil "unknown")))
      (cmacs-lattice-page-note "Encryption is starting."))
     ((equal crossed "untrusted")
      (cmacs-lattice-page-note
       "This session is not verified: others warn about it, and it has no \
old messages.")
      (cmacs-lattice-page-button
       "Verify it with the recovery key"
       (lambda () (cmacs-lattice-security--with-secret
                   "security.unlock" "This session is verified")))
      (cmacs-lattice-page-note
       "Or verify it from another session of yours, below."))
     ((or (equal crossed "not-set-up")
          (not (cmacs-lattice--get 'secret_storage s)))
      (cmacs-lattice-page-note
       "Without a recovery key, encrypted messages are lost with your last \
session.")
      (cmacs-lattice-page-button
       "Set up recovery" (lambda () (cmacs-lattice-security--setup nil)))))
    (when (member backup '("untrusted" "trusted-no-key"))
      (cmacs-lattice-page-button
       "Open the key backup with the recovery key"
       (lambda () (cmacs-lattice-security--with-secret
                   "security.unlock" "The key backup is open"))))
    ;; the recovery key would not open the backup on a new session
    (when (and (equal (cmacs-lattice--get 'backup_key s) "not-stored")
               (cmacs-lattice--get 'secret_storage s))
      (cmacs-lattice-page-note
       "The key of your backup is only in this session: lost with it, your \
old messages cannot be read.")
      (cmacs-lattice-page-button
       "Store it under the recovery key"
       (lambda () (cmacs-lattice-page-do "security.store_backup_key"
                                         "Stored"))))
    (when (equal backup "none")
      (cmacs-lattice-page-button
       "Turn on the key backup"
       (lambda () (cmacs-lattice-page-do "security.enable_backup"
                                         "The key backup is on"))))
    (when (equal backup "enabled")
      (if (cmacs-lattice--get 'restoring s)
          (cmacs-lattice-page-button
           (format "Stop restoring (%d of %d keys)"
                   (or (cmacs-lattice--get 'restore_imported s) 0)
                   (or (cmacs-lattice--get 'restore_total s) 0))
           (lambda () (cmacs-lattice-page-do "security.cancel_restore"
                                             "Stopping")))
        (cmacs-lattice-page-button
         "Restore old keys from the backup"
         (lambda () (cmacs-lattice-page-do "security.restore_backup"
                                           "Keys restored")))))
    (when (cmacs-lattice--get 'secret_storage s)
      (cmacs-lattice-page-button
       "Make a new recovery key"
       (lambda () (cmacs-lattice-security--setup t))))
    (when (member (cmacs-lattice--get 'dehydrated s)
                  '("active" "rehydrated" "needs-key"))
      (cmacs-lattice-page-button
       "Delete the device that receives while you are signed out"
       (lambda ()
         (when (yes-or-no-p "Delete the dehydrated device? ")
           (cmacs-lattice-page-do "security.delete_dehydrated" "Deleted"
                                  :forget_key t)))))
    (cmacs-lattice-page-heading "Your sessions")
    (cmacs-lattice-security--draw-devices
     cmacs-lattice-page-account
     (cmacs-lattice--get 'devices (cmacs-lattice-page-get :devices)))))

(defun cmacs-lattice-security--take-devices (user)
  "Return a function that takes a security.devices event about USER."
  (lambda (params)
    (when (equal (cmacs-lattice--get 'user_id params) user)
      (setq cmacs-lattice-page--data
            (plist-put cmacs-lattice-page--data :devices params)))))

(defun cmacs-lattice-security ()
  "Show your sessions, recovery and the key backup."
  (interactive)
  (let ((account (cmacs-lattice-account)))
    (cmacs-lattice-page
     "security" #'cmacs-lattice-security--draw
     :account account
     :events `((accounts)
               ("security.devices"
                . ,(cmacs-lattice-security--take-devices account)))
     :open (lambda ()
             (cmacs-lattice-page-ask :devices "security.devices"
                                     :user_id account)))))

(defun cmacs-lattice-security-user (user &optional room)
  "Show the sessions of USER, whom you share ROOM with."
  (interactive (list (read-string "User (@name:server): ")))
  (let ((account (cmacs-lattice-account)))
    (cmacs-lattice-page
     (format "sessions of %s" user)
     (lambda ()
       (let ((known (cmacs-lattice-page-get :devices)))
         (cmacs-lattice-page-heading user)
         (cmacs-lattice-page-field "Trust" (or (cmacs-lattice--get 'trust known)
                                               "none"))
         (when room
           (cmacs-lattice-page-button
            "Verify this person"
            (lambda () (cmacs-lattice-security-verify account user nil room))))
         (when (equal (cmacs-lattice--get 'trust known) "identity-changed")
           (cmacs-lattice-page-button
            "Accept the new identity"
            (lambda ()
              (when (yes-or-no-p "Their identity changed.  Did they tell \
you, some other way, that they reset it? ")
                (cmacs-lattice-page-do "security.acknowledge_identity"
                                       "Accepted" :user_id user)))))
         (cmacs-lattice-page-heading "Sessions")
         (cmacs-lattice-security--draw-devices
          user (cmacs-lattice--get 'devices known))))
     :account account
     :events `(("security.devices"
                . ,(cmacs-lattice-security--take-devices user)))
     :open (lambda ()
             (cmacs-lattice-page-ask :devices "security.devices"
                                     :user_id user)))))

(provide 'cmacs-lattice-security)
;;; cmacs-lattice-security.el ends here
