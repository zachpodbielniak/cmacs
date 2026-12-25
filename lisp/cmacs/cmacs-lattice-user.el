;;; cmacs-lattice-user.el --- The Matrix account -*- lexical-binding: t; -*-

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

;; `M-x cmacs-lattice-settings': the profile, the password, e-mail
;; addresses, notifications, push gateways, ignored users; signing in
;; and linking a device with a QR code; and the lock.

;;; Code:

(require 'cmacs-lattice-page)
(require 'cmacs-lattice-chat)
(require 'cmacs-lattice-security)

(defconst cmacs-lattice-user--toggles
  '(("direct" . "Direct chats") ("group" . "Rooms")
    ("mentions" . "Mentions of you") ("keywords" . "Keywords")
    ("invites" . "Invitations") ("calls" . "Calls")))

(defun cmacs-lattice-user--draw ()
  "Draw the page."
  (let* ((state (cmacs-lattice--state cmacs-lattice-page-account))
         (rules (cmacs-lattice--get 'notifications state))
         (name (cmacs-lattice--get 'display_name state)))
    (cmacs-lattice-page-heading "Profile")
    (cmacs-lattice-page-field "Account" cmacs-lattice-page-account)
    (cmacs-lattice-page-field "Server" (cmacs-lattice--get 'homeserver state))
    (cmacs-lattice-page-field
     "Name" (cmacs-lattice--one-line name)
     (lambda () (cmacs-lattice-page-do "account.set_display_name" "Changed"
                                       :name (read-string "Name: " name))))
    (cmacs-lattice-page-field
     "Picture" (if (cmacs-lattice--get 'avatar_mxc state) "yes" nil)
     (lambda ()
       (cmacs-lattice-page-do
        "account.set_avatar" "Changed" :path
        (expand-file-name (read-file-name "Picture: " nil nil t)))))
    (cmacs-lattice-page-field
     "Status" (cmacs-lattice--one-line (cmacs-lattice--get 'status_message
                                                           state))
     (lambda ()
       (cmacs-lattice-page-do "account.set_status" "Changed" :status
                              (read-string "Status (empty: none): "))))
    (cmacs-lattice-page-heading "Notifications")
    (if (null rules) (cmacs-lattice-page-note "Not known yet.")
      (dolist (toggle cmacs-lattice-user--toggles)
        (let ((on (member (car toggle) (cmacs-lattice--get 'enabled rules))))
          (cmacs-lattice-page-field
           (cdr toggle) (if on "on" "off")
           (lambda () (cmacs-lattice-page-do
                       "notifications.set_enabled" "Changed"
                       :toggle (car toggle) :enabled (not on))))))
      (dolist (word (cmacs-lattice--get 'keywords rules))
        (cmacs-lattice-page-item
         (format "keyword \"%s\"" (cmacs-lattice--one-line word))
         (lambda ()
           (when (y-or-n-p (format "Remove \"%s\"? " word))
             (cmacs-lattice-page-do "notifications.remove_keyword" "Removed"
                                    :keyword word)))))
      (cmacs-lattice-page-button
       "Add a keyword"
       (lambda () (cmacs-lattice-page-do "notifications.add_keyword" "Added"
                                         :keyword (read-string "Word: ")))))
    (cmacs-lattice-page-heading "E-mail addresses and phone numbers")
    (dolist (address (cmacs-lattice--get 'addresses
                                         (cmacs-lattice-page-get :addresses)))
      (let ((what (cmacs-lattice--get 'address address)))
        (cmacs-lattice-page-item
         what
         (lambda ()
           (when (yes-or-no-p (format "Remove %s? " what))
             (cmacs-lattice-page-do
              "admin.remove_address" "Removed" :address what
              :medium (cmacs-lattice--get 'medium address)))))))
    (if (cmacs-lattice--get 'email_pending state)
        (progn
          (cmacs-lattice-page-button
           "I opened the link in the mail"
           (lambda () (cmacs-lattice-page-do "admin.confirm_email" "Added")))
          (cmacs-lattice-page-button
           "Give up adding it"
           (lambda () (cmacs-lattice-page-do "admin.cancel_email" "Stopped"))))
      (cmacs-lattice-page-button
       "Add an e-mail address"
       (lambda () (cmacs-lattice-page-do
                   "admin.request_email" "A mail is on its way: open its link"
                   :email (read-string "Address: ")))))
    (cmacs-lattice-page-heading "Push gateways")
    (dolist (pusher (cmacs-lattice--get 'pushers
                                        (cmacs-lattice-page-get :pushers)))
      (cmacs-lattice-page-item
       (format "%s  %s  %s"
               (cmacs-lattice--one-line
                (or (cmacs-lattice--get 'app_name pusher)
                    (cmacs-lattice--get 'app_id pusher)))
               (cmacs-lattice--one-line (cmacs-lattice--get 'device_name
                                                            pusher))
               (or (cmacs-lattice--get 'url pusher)
                   (cmacs-lattice--get 'kind pusher) ""))
       (lambda ()
         (when (yes-or-no-p "Remove this gateway?  That device gets no more \
notifications. ")
           (cmacs-lattice-page-do
            "pushers.remove" "Removed"
            :app_id (cmacs-lattice--get 'app_id pusher)
            :pushkey (cmacs-lattice--get 'pushkey pusher))))))
    (cmacs-lattice-page-button
     "Add one (UnifiedPush or your own)"
     (lambda ()
       (cmacs-lattice-page-do
        "pushers.add" "Added" :url (read-string "Gateway (https://...): ")
        :pushkey (read-string "Push key or endpoint: ")
        :app_id (read-string "App id: " "org.lattice.push")
        :device_name (read-string "Name: " (system-name)))))
    (cmacs-lattice-page-heading "Ignored users")
    (let ((ignored (cmacs-lattice--get 'ignored_users state)))
      (unless ignored (cmacs-lattice-page-note "Nobody."))
      (dolist (user ignored)
        (cmacs-lattice-page-item
         user (lambda ()
                (when (y-or-n-p (format "Stop ignoring %s? " user))
                  (cmacs-lattice-page-do "account.ignore_user"
                                         "No longer ignored" :user_id user
                                         :ignore nil))))))
    (cmacs-lattice-page-heading "Account")
    (cmacs-lattice-page-button "Sessions, recovery and verification"
                               #'cmacs-lattice-security)
    (cmacs-lattice-page-button "Sign in another device with a QR code"
                               #'cmacs-lattice-link-device)
    (cmacs-lattice-page-button "Change the password"
                               #'cmacs-lattice-user--password)
    (cmacs-lattice-page-button "Sign out here" #'cmacs-lattice-sign-out)
    (cmacs-lattice-page-button "Deactivate the account, for good"
                               #'cmacs-lattice-user--deactivate)))

(defun cmacs-lattice-settings ()
  "Show the account: profile, notifications, addresses, password."
  (interactive)
  (cmacs-lattice-page
   "account" #'cmacs-lattice-user--draw :events '(accounts)
   :open (lambda ()
           (cmacs-lattice-page-ask :addresses "admin.addresses")
           (cmacs-lattice-page-ask :pushers "pushers.list"))))

(defun cmacs-lattice-user--password ()
  "Change the password of this page's account."
  (when-let* ((password (cmacs-lattice-read-secret "New password: " t)))
    (cmacs-lattice-page-do
     "admin.change_password" "The password is changed" :password password
     :sign_out_others (and (y-or-n-p "Sign out every other session? ") t))
    (clear-string password)))

(defun cmacs-lattice-user--deactivate ()
  "Deactivate this page's account."
  (when (yes-or-no-p "Deactivate the account?  Nobody can undo that, and the \
name is gone too. ")
    ;; the daemon compares this with the user id, and the server asks for
    ;; the password
    (cmacs-lattice-page-do
     "admin.deactivate" "Deactivated"
     :confirmation (read-string (format "Type %s to go on: "
                                        cmacs-lattice-page-account))
     :erase (and (y-or-n-p "Ask the server to erase your messages too? ") t))))

(defun cmacs-lattice-sign-out ()
  "Sign the account in use out, in every lattice client."
  (interactive)
  (let* ((account (or (and (derived-mode-p 'cmacs-lattice-page-mode)
                           cmacs-lattice-page-account)
                      (cmacs-lattice-account)))
         (security (cmacs-lattice--get 'security
                                       (cmacs-lattice--state account))))
    (when (yes-or-no-p
           (format "Sign out %s%s? " account
                   (if (equal (cmacs-lattice--get 'key_backup security)
                              "enabled")
                       "" "; without a key backup, encrypted messages may be \
lost")))
      (cmacs-lattice-request
       "account.logout"
       (list :account account
             :delete_local (and (y-or-n-p "Delete its messages and keys from \
this computer? ") t))
       (cmacs-lattice--done "Signed out")))))

;;;; QR codes

(defun cmacs-lattice-user--qr (id title start)
  "Show the QR attempt ID called TITLE; START asks for it."
  (cmacs-lattice-page
   title
   (lambda ()
     (let* ((s (cmacs-lattice-page-get :state))
            (state (cmacs-lattice--get 'state s))
            (modules (cmacs-lattice--get 'modules s)))
       (cmacs-lattice-page-heading title)
       (when-let* ((status (cmacs-lattice--get 'status s)))
         (cmacs-lattice-page-note (cmacs-lattice--one-line status)))
       (insert "\n")
       (when (and modules (equal state "showing"))
         (if (not (display-graphic-p))
             (cmacs-lattice-page-note "This frame shows no pictures.")
           (insert "  ")
           (insert-image (cmacs-lattice-qr-image
                          (base64-decode-string modules)
                          (cmacs-lattice--get 'width s)))
           (insert "\n\n")
           (cmacs-lattice-page-note "Scan this with the other device.")))
       (when (equal state "show-code")
         (cmacs-lattice-page-field
          "Type this there" (format "%02d" (or (cmacs-lattice--get
                                                'check_code s) 0))))
       (when (equal state "confirm-code")
         (cmacs-lattice-page-button
          "Type the number the other device shows"
          (lambda () (cmacs-lattice-page-do
                      "qr.confirm" nil :id id
                      :code (read-number "Number: ")))))
       (when-let* ((code (cmacs-lattice--get 'user_code s)))
         (cmacs-lattice-page-field "Code" code))
       (when-let* ((uri (cmacs-lattice--get 'uri s)))
         (cmacs-lattice-page-button "Allow it on the server's page"
                                    (lambda () (cmacs-lattice--browse uri))))
       (unless (member state '("done" "failed"))
         (cmacs-lattice-page-button
          "Cancel" (lambda () (cmacs-lattice-page-do "qr.cancel" "Cancelled"
                                                     :id id))))))
   :events `(("qr.state"
              . ,(lambda (params)
                   (when (equal (cmacs-lattice--get 'id params) id)
                     (setq cmacs-lattice-page--data
                           (plist-put cmacs-lattice-page--data :state
                                      params)))))))
  (funcall start))

(defun cmacs-lattice-user--qr-start (title params)
  "Start the QR attempt called TITLE with PARAMS, a plist."
  (let* ((id (cmacs-lattice--id))
         (scanned (and (y-or-n-p "Does the other device show the code (else \
it is shown here)? ")
                       (cmacs-lattice-read-qr-file))))
    (cmacs-lattice-user--qr
     id title
     (lambda ()
       (cmacs-lattice-request
        "qr.start" (append (list :id id :scanned scanned) params)
        (cmacs-lattice--done "It is signed in"))))))

(defun cmacs-lattice-link-device ()
  "Sign in another device of yours with a QR code."
  (interactive)
  (cmacs-lattice-user--qr-start "Link a device"
                                (list :account (cmacs-lattice-account))))

(defun cmacs-lattice-sign-in-qr (homeserver)
  "Sign in at HOMESERVER with a device that is signed in, by QR code."
  (interactive (list (read-string "Homeserver: " nil nil "matrix.org")))
  (cmacs-lattice--ensure)
  (cmacs-lattice-user--qr-start "Sign in with a QR code"
                                (list :new_device t :homeserver homeserver)))

;;;; The lock

;; A screen guard, not a vault: it takes the messages out of Emacs and has
;; the daemon refuse this client's questions, so nobody who walks by reads
;; them.  Somebody who can evaluate Lisp in this Emacs can connect again.

(defcustom cmacs-lattice-lock-after nil
  "Minutes without a key after which the Matrix buffers lock, or nil."
  :type '(choice (const :tag "Never" nil) integer)
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'cmacs-lattice-user--watch-idle)
           (cmacs-lattice-user--watch-idle)))
  :group 'cmacs-lattice)

(defvar cmacs-lattice-locked nil "Non-nil while the client is locked.")
(defvar cmacs-lattice-user--idle nil "The timer of the lock, or nil.")
(defvar cmacs-lattice-user--reopen nil "The rooms to open after unlocking.")

(defun cmacs-lattice-user--pin-file ()
  "Return the file with the hash of the PIN."
  (expand-file-name "cmacs/lattice-lock"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state")))

(defun cmacs-lattice-user--hash (pin salt)
  "Return the slow hash of PIN with SALT."
  (let ((key (secure-hash 'sha512 (concat salt (encode-coding-string
                                                pin 'utf-8))
                          nil nil t)))
    (dotimes (_ 100000)
      (setq key (secure-hash 'sha512 (concat key salt) nil nil t)))
    (base64-encode-string key t)))

(defun cmacs-lattice-set-pin ()
  "Set the PIN or passphrase that opens the lock."
  (interactive)
  (let ((pin (or (cmacs-lattice-read-secret "New PIN or passphrase: " t)
                 (user-error "No PIN was set")))
        ;; Emacs reads no part of a device, so head does
        (salt (with-temp-buffer
                (set-buffer-multibyte nil)
                (let ((coding-system-for-read 'binary))
                  (unless (and (eq 0 (call-process "head" nil t nil "-c" "32"
                                                   "/dev/urandom"))
                               (= 32 (buffer-size)))
                    (error "No random numbers for the salt")))
                (base64-encode-string (buffer-string) t)))
        (file (cmacs-lattice-user--pin-file)))
    (when (< (length pin) 4) (user-error "At least four characters"))
    (with-file-modes #o700 (make-directory (file-name-directory file) t))
    (with-file-modes #o600
      (write-region (concat salt "\n" (cmacs-lattice-user--hash pin salt)
                            "\n")
                    nil file nil 'quiet))
    (clear-string pin)
    (message "The PIN is set")))

(defun cmacs-lattice-user--tell-lock ()
  "Tell the daemon whether this client is locked."
  (when (cmacs-lattice-connected-p)
    (cmacs-lattice-request
     "client.state" (list :locked (if cmacs-lattice-locked t :false)
                          :active (if cmacs-lattice-locked :false t))
     #'ignore)))

(defun cmacs-lattice-lock ()
  "Lock: close every Matrix buffer until the PIN is given.
What is written and not sent is kept."
  (interactive)
  (unless (file-exists-p (cmacs-lattice-user--pin-file))
    (if (called-interactively-p 'interactive) (cmacs-lattice-set-pin)
      (user-error "Set a PIN first: M-x cmacs-lattice-set-pin")))
  (unless cmacs-lattice-locked
    (setq cmacs-lattice-locked t
          cmacs-lattice-user--reopen
          (mapcar (lambda (buffer)
                    (with-current-buffer buffer
                      (list cmacs-lattice-chat--room
                            cmacs-lattice-chat--account
                            cmacs-lattice-chat--thread
                            (cmacs-lattice-chat--input-string))))
                  (cmacs-lattice-chat--buffers nil nil)))
    (cmacs-lattice-user--tell-lock)
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (derived-mode-p 'cmacs-lattice-chat-mode
                              'cmacs-lattice-rooms-mode
                              'cmacs-lattice-page-mode)
          (let ((inhibit-read-only t) (inhibit-modification-hooks t)
                (kill-buffer-query-functions nil))
            (erase-buffer)
            (kill-buffer buffer)))))
    (message "lattice is locked")))

(defun cmacs-lattice-unlock ()
  "Ask for the PIN and open the lock."
  (interactive)
  (when cmacs-lattice-locked
    (pcase-let* ((`(,salt ,hash . ,_)
                  (split-string (with-temp-buffer
                                  (insert-file-contents
                                   (cmacs-lattice-user--pin-file))
                                  (buffer-string))
                                "\n"))
                 (pin (read-passwd "lattice is locked.  PIN: "))
                 (right (equal hash (cmacs-lattice-user--hash pin salt))))
      (clear-string pin)
      (unless right
        (sleep-for 1)
        (user-error "Wrong PIN")))
    (setq cmacs-lattice-locked nil)
    (cmacs-lattice-user--tell-lock)
    (let ((rooms cmacs-lattice-user--reopen))
      (setq cmacs-lattice-user--reopen nil)
      (save-window-excursion
        (pcase-dolist (`(,room ,account ,thread ,text) rooms)
          (with-current-buffer (cmacs-lattice-open-room room account thread)
            (cmacs-lattice-chat--set-input text)))))))

(defun cmacs-lattice-user--guard (&rest _)
  "Ask for the PIN before a Matrix buffer is shown while it is locked."
  (when cmacs-lattice-locked (cmacs-lattice-unlock)))

(dolist (function '(cmacs-lattice-rooms cmacs-lattice-open-room
                    cmacs-lattice-page cmacs-lattice--room-choices))
  (advice-add function :before #'cmacs-lattice-user--guard))

(defun cmacs-lattice-user--watch-idle ()
  "Start or stop the timer of `cmacs-lattice-lock-after'."
  (when (timerp cmacs-lattice-user--idle)
    (cancel-timer cmacs-lattice-user--idle))
  (setq cmacs-lattice-user--idle
        (and cmacs-lattice-lock-after
             (run-with-idle-timer
              (* 60 cmacs-lattice-lock-after) t
              (lambda ()
                (when (and (cmacs-lattice-connected-p)
                           (file-exists-p (cmacs-lattice-user--pin-file)))
                  (cmacs-lattice-lock)))))))

(defun cmacs-lattice-user--connected (what)
  "Lock a new connection as well when WHAT is one."
  (when (and (eq what 'connection) cmacs-lattice-locked)
    (cmacs-lattice-user--tell-lock)))

(add-hook 'cmacs-lattice-changed-functions #'cmacs-lattice-user--connected)
(cmacs-lattice-user--watch-idle)

(provide 'cmacs-lattice-user)
;;; cmacs-lattice-user.el ends here
