;;; cmacs-lattice.el --- Matrix, over the lattice daemon -*- lexical-binding: t; -*-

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

;; `M-x cmacs-lattice' is a Matrix client.  It holds no account and no
;; key: the lattice daemon does, one process for every window, terminal
;; and Emacs that shows them, and this is a client of it like the others.
;;
;; This file is the connection and what is known of the accounts.  The
;; socket is C (cmacs/lattice/); it hands over one line of JSON at a
;; time and nothing here ever waits for an answer, because under --gowl
;; this thread is the desktop's.  A request takes a callback.
;;
;; A handler runs inside a GLib callback, where asking the user anything
;; is refused.  So every question goes through `cmacs-lattice--soon'.
;;
;; The protocol is docs/architecture/daemon.org in lattice.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar cmacs-lattice--message-function)
(defvar cmacs-lattice--state-function)
(declare-function cmacs-lattice--default-socket "cmacs-lattice-defuns.c" ())
(declare-function cmacs-lattice--open "cmacs-lattice-defuns.c" (path))
(declare-function cmacs-lattice--send "cmacs-lattice-defuns.c" (handle line))
(declare-function cmacs-lattice--close "cmacs-lattice-defuns.c" (handle))
(declare-function cmacs-lattice--open-p "cmacs-lattice-defuns.c" (handle))
(declare-function cmacs-lattice-rooms "cmacs-lattice-rooms" ())
(declare-function cmacs-lattice-open-room "cmacs-lattice-chat"
                  (room &optional account thread))

(defgroup cmacs-lattice nil
  "Matrix, over the lattice daemon."
  :group 'cmacs
  :prefix "cmacs-lattice-")

(defcustom cmacs-lattice-program nil
  "The lattice program, which starts the daemon when none runs.
With nil that is the one cmacs was built with: the checkout's own under
`just run', else the installed one."
  :type '(choice (const :tag "The one of this cmacs" nil) file))

(defcustom cmacs-lattice-socket nil
  "The daemon's socket, or nil for the one of the user's own accounts."
  :type '(choice (const :tag "The user's own" nil) file))

(defcustom cmacs-lattice-start-daemon t
  "Whether `cmacs-lattice' starts the daemon when none runs.
A connection that is lost is made again when there is a daemon, but does
not start one: somebody may just have stopped it."
  :type 'boolean)

(defcustom cmacs-lattice-show-rooms nil
  "Whether cmacs shows a room when a lattice notification is clicked.
With nil the daemon asks another client with a window, or starts one."
  :type 'boolean)

(defconst cmacs-lattice--protocol 1)
(defconst cmacs-lattice--needs "0.55.0"
  "The first lattice with a daemon.
An older one takes `lattice daemon start' for a request to show its
window, so the version is asked first.")

;; -33000 - LATTICE_ERROR_NEEDS_CONFIRMATION
(defconst cmacs-lattice--needs-confirmation -33011)

(define-error 'cmacs-lattice-error "lattice")

;;;; State

(defvar cmacs-lattice--handle nil "The connection, or nil.")
(defvar cmacs-lattice--greeted nil "Non-nil once the daemon said hello.")
(defvar cmacs-lattice--loaded nil
  "Non-nil once the daemon has opened its accounts.")
(defvar cmacs-lattice--wanted nil
  "Non-nil while there should be a connection.")
(defvar cmacs-lattice--retry nil "The timer of the next attempt, or nil.")
(defvar cmacs-lattice--delay 1 "Seconds until the next attempt.")
(defvar cmacs-lattice--starting nil
  "The process that starts the daemon, or nil.")
(defvar cmacs-lattice--next-id 0)
(defvar cmacs-lattice--pending (make-hash-table :test #'eql)
  "Request id to callback.")
(defvar cmacs-lattice--accounts nil
  "The accounts: an alist of user id to state, an alist itself.")
(defvar cmacs-lattice--active nil "The user id of the account in use.")
(defvar cmacs-lattice--rooms (make-hash-table :test #'equal)
  "(ACCOUNT . ROOM-ID) to the room, an alist.")
(defvar cmacs-lattice--groups nil
  "The groups of the room list: an alist of user id to (ORDER . FOLDED).")
(defvar cmacs-lattice--folders nil
  "The smart folders, as the daemon describes them.")
(defvar cmacs-lattice--asking nil
  "The id of the daemon's question the minibuffer shows, or nil.")
(defvar cmacs-lattice--dropped nil
  "Ids of the daemon's questions that were taken back.")
(defvar cmacs-lattice--problem nil
  "Why there is no connection, or nil.")

(defvar cmacs-lattice-changed-functions nil
  "Called with what changed: `connection', `accounts' or `rooms'.")
(defvar cmacs-lattice-event-functions nil
  "Called with the name and the parameters of each event of the daemon.")

(defun cmacs-lattice--soon (function &rest args)
  "Call FUNCTION with ARGS from the command loop, where it may ask."
  (apply #'run-at-time 0 nil function args))

(defun cmacs-lattice--get (key object)
  "Return the member KEY of the parsed OBJECT."
  (cdr (assq key object)))

(defun cmacs-lattice-connected-p ()
  "Return non-nil while the daemon answers."
  (and cmacs-lattice--handle cmacs-lattice--greeted t))

(defun cmacs-lattice-account ()
  "Return the user id of the account in use, or nil."
  (or cmacs-lattice--active (caar cmacs-lattice--accounts)))

(defun cmacs-lattice-room (room-id &optional account)
  "Return what is known of ROOM-ID of ACCOUNT, an alist, or nil."
  (gethash (cons (or account (cmacs-lattice-account)) room-id)
           cmacs-lattice--rooms))

(defun cmacs-lattice-rooms-of (account)
  "Return the rooms of ACCOUNT, the last active first."
  (let (rooms)
    (maphash (lambda (key room)
               (when (equal (car key) account) (push room rooms)))
             cmacs-lattice--rooms)
    (sort rooms (lambda (a b)
                  (> (or (cmacs-lattice--get 'last_activity_ms a) 0)
                     (or (cmacs-lattice--get 'last_activity_ms b) 0))))))

(defun cmacs-lattice--one-line (text)
  "Return TEXT of a room on one line, without control or bidi characters.
Names and topics are written by strangers."
  (let ((clean (replace-regexp-in-string
                "[[:cntrl:]\u200e\u200f\u202a-\u202e\u2066-\u2069]+" " "
                (or text ""))))
    (string-trim clean)))

(defun cmacs-lattice-room-name (room)
  "Return the name to show for ROOM."
  (let ((name (cmacs-lattice--one-line (cmacs-lattice--get 'name room))))
    (if (string-empty-p name)
        (or (cmacs-lattice--get 'canonical_alias room)
            (cmacs-lattice--get 'room_id room) "?")
      name)))

(defun cmacs-lattice--changed (what)
  "Tell the buffers that WHAT changed."
  (run-hook-with-args 'cmacs-lattice-changed-functions what))

;;;; Messages

(defun cmacs-lattice--write (object)
  "Send OBJECT, an alist; return nil when nobody is there."
  (and cmacs-lattice--handle
       (cmacs-lattice--send
        cmacs-lattice--handle
        (json-serialize (cons '(jsonrpc . "2.0") object)
                        :false-object :false :null-object nil))))

(defun cmacs-lattice--params (plist)
  "Return PLIST as an object, without the members that are nil."
  (let ((object (cl-loop for (key value) on plist by #'cddr
                         when value
                         collect (cons (intern (substring (symbol-name key) 1))
                                       value))))
    (or object (make-hash-table))))

(defun cmacs-lattice-request (method plist &optional callback)
  "Ask the daemon METHOD with PLIST; the answer goes to CALLBACK.
A nil value in PLIST is left out; say :false for false and use vectors
for arrays.  CALLBACK is called with the result and nil, or with nil and
the error, a plist of :code and :message.  Without one, an error is a
message in the echo area.  Return the request's id."
  (let ((id (cl-incf cmacs-lattice--next-id)))
    (puthash id (or callback
                    (lambda (_result error)
                      (when error
                        (message "lattice: %s" (plist-get error :message)))))
             cmacs-lattice--pending)
    (unless (cmacs-lattice--write `((id . ,id) (method . ,method)
                                    (params . ,(cmacs-lattice--params plist))))
      (cmacs-lattice--soon #'cmacs-lattice--answer id nil
                           (list :code 0 :message
                                 "The lattice daemon is not running")))
    id))

(defun cmacs-lattice--answer (id result error)
  "Give the callback of request ID its RESULT or ERROR."
  (when-let* ((callback (gethash id cmacs-lattice--pending)))
    (remhash id cmacs-lattice--pending)
    (funcall callback result error)))

(defun cmacs-lattice--on-line (handle line)
  "Take LINE, one message, from HANDLE."
  (when (eql handle cmacs-lattice--handle)
    (let* ((message (json-parse-string line :object-type 'alist
                                       :array-type 'list
                                       :null-object nil :false-object nil))
           (method (cmacs-lattice--get 'method message))
           (id (cmacs-lattice--get 'id message))
           (params (cmacs-lattice--get 'params message)))
      (cond
       ((and method id) (cmacs-lattice--asked id method params))
       (method (cmacs-lattice--event method params))
       (t
        (let ((problem (cmacs-lattice--get 'error message)))
          (cmacs-lattice--answer
           id (cmacs-lattice--get 'result message)
           (and problem
                (list :code (cmacs-lattice--get 'code problem)
                      :message
                      (if (eql -32601 (cmacs-lattice--get 'code problem))
                          "the lattice daemon that is running is too old \
for this; restart it with the lattice of this cmacs"
                        (or (cmacs-lattice--get 'message problem)
                            "refused")))))))))))

(defun cmacs-lattice--done (text)
  "Return a callback that says TEXT, or what went wrong."
  (lambda (_result error)
    (cond (error (message "lattice: %s" (plist-get error :message)))
          (text (message "%s" text)))))

(defun cmacs-lattice--state (&optional account)
  "Return what is known of ACCOUNT, or of the one in use."
  (cdr (assoc (or account (cmacs-lattice-account)) cmacs-lattice--accounts)))

(defun cmacs-lattice--id ()
  "Return an id for something this client starts."
  (format "cmacs.%d.%d" (truncate (* 1000 (float-time)))
          (cl-incf cmacs-lattice--next-id)))

;;;; Events

(defun cmacs-lattice--take-accounts (params)
  "Take the accounts and the active one from PARAMS."
  (setq cmacs-lattice--accounts
        (mapcar (lambda (state)
                  (cons (cmacs-lattice--get 'user_id state) state))
                (cmacs-lattice--get 'accounts params)))
  (when-let* ((active (cmacs-lattice--get 'active params)))
    (setq cmacs-lattice--active active))
  (unless (assoc cmacs-lattice--active cmacs-lattice--accounts)
    (setq cmacs-lattice--active (caar cmacs-lattice--accounts)))
  (maphash (lambda (key _room)
             (unless (assoc (car key) cmacs-lattice--accounts)
               (remhash key cmacs-lattice--rooms)))
           cmacs-lattice--rooms)
  (cmacs-lattice--changed 'accounts))

(defun cmacs-lattice--take-rooms (params)
  "Take the rooms that changed from PARAMS."
  (let ((account (cmacs-lattice--get 'account params))
        (all (assq 'all params)))
    (when (or (assq 'group_order params) (assq 'groups_collapsed params))
      (setf (alist-get account cmacs-lattice--groups nil nil #'equal)
            (cons (cmacs-lattice--get 'group_order params)
                  (cmacs-lattice--get 'groups_collapsed params))))
    (dolist (room (cmacs-lattice--get 'rooms params))
      (puthash (cons account (cmacs-lattice--get 'room_id room)) room
               cmacs-lattice--rooms))
    (dolist (id (cmacs-lattice--get 'removed params))
      (remhash (cons account id) cmacs-lattice--rooms))
    (when all
      (let ((kept (make-hash-table :test #'equal)))
        (dolist (id (cdr all)) (puthash id t kept))
        (maphash (lambda (key _room)
                   (when (and (equal (car key) account)
                              (not (gethash (cdr key) kept)))
                     (remhash key cmacs-lattice--rooms)))
                 cmacs-lattice--rooms)))
    (cmacs-lattice--changed 'rooms)))

(defun cmacs-lattice--browse (uri)
  "Open URI, the server's sign-in page, in the browser."
  (if (string-match-p "\\`https?://" uri)
      (browse-url uri)
    (message "lattice: not a web page: %s" uri)))

(defun cmacs-lattice--event (method params)
  "Act on the event METHOD with PARAMS."
  (pcase method
    ("accounts.changed" (cmacs-lattice--take-accounts params))
    ("accounts.loaded"
     (setq cmacs-lattice--loaded t)
     (cmacs-lattice--take-accounts params)
     (when-let* ((problem (cmacs-lattice--get 'error params)))
       (message "lattice: %s" problem)))
    ("account.changed"
     (let* ((state (cmacs-lattice--get 'state params))
            (cell (assoc (cmacs-lattice--get 'account params)
                         cmacs-lattice--accounts)))
       (when (and cell state)
         ;; these come only when they are new
         (dolist (key '(notifications data scheduled held))
           (when-let* (((not (assq key state)))
                       (old (assq key (cdr cell))))
             (push old state)))
         (setcdr cell state)
         (cmacs-lattice--changed 'accounts))))
    ("rooms.changed" (cmacs-lattice--take-rooms params))
    ("account.action_failed"
     (message "lattice: %s" (or (cmacs-lattice--get 'message params)
                                "that did not work")))
    ("login.open_uri"
     (cmacs-lattice--soon #'cmacs-lattice--browse
                          (or (cmacs-lattice--get 'uri params) "")))
    ("window.show"
     (when-let* ((room (cmacs-lattice--get 'room params)))
       (cmacs-lattice--soon #'cmacs-lattice-open-room room
                            (cmacs-lattice--get 'account params))))
    ("cancel" (cmacs-lattice--take-back (cmacs-lattice--get 'id params))))
  (run-hook-with-args 'cmacs-lattice-event-functions method params))

;;;; Questions of the daemon

(defvar cmacs-lattice-frame-function nil
  "Called with the parameters of a call's picture and a function.
The function has no arguments and is to be called when the picture was
looked at: only then does the daemon write the next one.")

(defun cmacs-lattice--asked (id method params)
  "Answer the daemon's request ID for METHOD with PARAMS."
  (cond
   ((equal method "passphrase.ask")
    (cmacs-lattice--soon #'cmacs-lattice--ask-passphrase
                         cmacs-lattice--handle id params))
   ((and (equal method "call.frame") cmacs-lattice-frame-function)
    (let ((handle cmacs-lattice--handle))
      (funcall cmacs-lattice-frame-function params
               (lambda ()
                 (when (eql handle cmacs-lattice--handle)
                   (cmacs-lattice--write
                    `((id . ,id) (result . ,(make-hash-table)))))))))
   ;; something newer than this client
   (t (cmacs-lattice--write
       `((id . ,id) (error . ((code . -32601)
                              (message . "cmacs cannot do that"))))))))

(defun cmacs-lattice--ask-passphrase (handle id params)
  "Ask for the passphrase the daemon on HANDLE wants as ID with PARAMS."
  (cond
   ((or (not (eql handle cmacs-lattice--handle))
        (memql id cmacs-lattice--dropped))
    nil)
   ;; one question at a time, and never on top of what the user types
   ((or cmacs-lattice--asking (active-minibuffer-window))
    (run-at-time 1 nil #'cmacs-lattice--ask-passphrase handle id params))
   (t
    (let ((secret nil))
      (setq cmacs-lattice--asking id)
      (unwind-protect
          (setq secret
                (condition-case nil
                    (read-passwd
                     (format "lattice: %s: "
                             (cmacs-lattice--one-line
                              (or (cmacs-lattice--get 'detail params)
                                  (cmacs-lattice--get 'title params)
                                  "passphrase")))
                     (cmacs-lattice--get 'create params))
                  (quit nil)))
        (setq cmacs-lattice--asking nil)
        (when (and (eql handle cmacs-lattice--handle)
                   (not (memql id cmacs-lattice--dropped)))
          (cmacs-lattice--write
           (if (and secret (not (string-empty-p secret)))
               `((id . ,id) (result . ((passphrase . ,secret))))
             `((id . ,id) (error . ((code . -32800)
                                    (message . "Cancelled")))))))
        (when secret (clear-string secret)))))))

(defun cmacs-lattice--take-back (id)
  "The daemon no longer wants an answer to its question ID."
  (push id cmacs-lattice--dropped)
  (when (eql id cmacs-lattice--asking)
    (cmacs-lattice--soon
     (lambda ()
       (when (and (eql id cmacs-lattice--asking) (active-minibuffer-window))
         (message "lattice: answered in another window")
         (abort-recursive-edit))))))

;;;; The connection

(defun cmacs-lattice--supported ()
  "Signal an error unless this cmacs has the client's C half."
  (unless (fboundp 'cmacs-lattice--open)
    (user-error "This cmacs was built without --with-cmacs-lattice")))

(defun cmacs-lattice--connect ()
  "Start connecting."
  (when cmacs-lattice--retry
    (cancel-timer cmacs-lattice--retry)
    (setq cmacs-lattice--retry nil))
  (setq cmacs-lattice--message-function #'cmacs-lattice--on-line
        cmacs-lattice--state-function #'cmacs-lattice--on-state
        cmacs-lattice--greeted nil
        cmacs-lattice--dropped nil
        cmacs-lattice--handle
        (cmacs-lattice--open (or cmacs-lattice-socket
                                 (cmacs-lattice--default-socket)))))

(defun cmacs-lattice--retry-later ()
  "Try again in a while."
  (when (and cmacs-lattice--wanted (not cmacs-lattice--retry))
    (setq cmacs-lattice--retry
          (run-at-time cmacs-lattice--delay nil
                       (lambda ()
                         (setq cmacs-lattice--retry nil)
                         (when (and cmacs-lattice--wanted
                                    (not cmacs-lattice--handle))
                           (cmacs-lattice--connect))))
          cmacs-lattice--delay (min 30 (* 2 cmacs-lattice--delay)))))

(defun cmacs-lattice--on-state (handle state why)
  "HANDLE is STATE now: `open', or `closed' because of WHY."
  (when (eql handle cmacs-lattice--handle)
    (if (eq state 'open)
        (cmacs-lattice--hello)
      (let ((was cmacs-lattice--greeted)
            (waiting (hash-table-values cmacs-lattice--pending)))
        (setq cmacs-lattice--handle nil
              cmacs-lattice--greeted nil
              cmacs-lattice--problem why)
        (clrhash cmacs-lattice--pending)
        (dolist (callback waiting)
          (funcall callback nil
                   '(:code 0 :message "The lattice daemon is not running")))
        (when (and cmacs-lattice--asking (active-minibuffer-window))
          (cmacs-lattice--take-back cmacs-lattice--asking))
        (cond
         ((not cmacs-lattice--wanted) nil)
         ;; the first attempt of `cmacs-lattice': nobody listens yet
         ((and (eq cmacs-lattice--wanted 'start) cmacs-lattice-start-daemon)
          (setq cmacs-lattice--wanted t)
          (cmacs-lattice--soon #'cmacs-lattice--start))
         (t (cmacs-lattice--retry-later)))
        (when was
          (message "lattice: %s" why))
        (cmacs-lattice--changed 'connection)))))

(defun cmacs-lattice--hello ()
  "Introduce this client."
  (cmacs-lattice-request
   "hello"
   (list :protocol cmacs-lattice--protocol :name "cmacs"
         :window (if cmacs-lattice-show-rooms t :false))
   (lambda (result error)
     (if error
         (progn
           (message "lattice: %s" (plist-get error :message))
           (cmacs-lattice-disconnect))
       (setq cmacs-lattice--greeted t
             cmacs-lattice--wanted t
             cmacs-lattice--delay 1
             cmacs-lattice--problem nil
             cmacs-lattice--loaded (cmacs-lattice--get 'loaded result))
       (cmacs-lattice--take-accounts result)
       (cmacs-lattice--changed 'connection)))))

;;;; Starting the daemon

(defun cmacs-lattice--program ()
  "Return the lattice program to run."
  (or cmacs-lattice-program
      ;; next to this file in a checkout, never in an installed tree
      (when-let* ((file (or (locate-library "cmacs-lattice.el")
                            (locate-library "cmacs-lattice")))
                  (built (expand-file-name
                          "../../deps/lattice/build/release/lattice"
                          (file-name-directory file)))
                  ((file-executable-p built)))
        built)
      "lattice"))

(defun cmacs-lattice--run (args callback)
  "Run lattice with ARGS; call CALLBACK with its exit status and output."
  (let* ((buffer (generate-new-buffer " *cmacs-lattice*" t))
         ;; a lattice that is not installed does not find what it ships
         (plugins (expand-file-name "../../data/plugins/builtin"
                                    (file-name-directory
                                     (or (executable-find
                                          (cmacs-lattice--program))
                                         "/"))))
         (process-environment
          (if (and (file-directory-p plugins)
                   (null (getenv "LATTICE_PLUGINS_DIR")))
              (cons (concat "LATTICE_PLUGINS_DIR=" plugins)
                    process-environment)
            process-environment)))
    (condition-case err
        (make-process
         :name "cmacs-lattice" :buffer buffer :noquery t
         :connection-type 'pipe
         :command (cons (cmacs-lattice--program) args)
         :sentinel
         (lambda (process _event)
           (when (memq (process-status process) '(exit signal))
             (let ((output (if (buffer-live-p buffer)
                               (with-current-buffer buffer
                                 (string-trim (buffer-string)))
                             "")))
               (when (buffer-live-p buffer) (kill-buffer buffer))
               (funcall callback (process-exit-status process) output)))))
      (error
       (kill-buffer buffer)
       (funcall callback 127 (error-message-string err))
       nil))))

(defun cmacs-lattice--no-daemon (why)
  "The daemon was not started: say WHY."
  (setq cmacs-lattice--starting nil
        cmacs-lattice--wanted nil
        cmacs-lattice--problem why)
  (message "lattice: %s" why)
  (cmacs-lattice--changed 'connection))

(defun cmacs-lattice--start ()
  "Start the daemon, then connect."
  (setq cmacs-lattice--problem "Starting the lattice daemon")
  (setq cmacs-lattice--starting
        (cmacs-lattice--run
         '("--version")
         (lambda (status output)
           (cond
            ((/= status 0)
             (cmacs-lattice--no-daemon
              (format "%s does not run: %s" (cmacs-lattice--program) output)))
            ((not (and (string-match "^lattice \\([0-9.]+[0-9]\\)" output)
                       (version<= cmacs-lattice--needs
                                  (match-string 1 output))))
             (cmacs-lattice--no-daemon
              (format "%s is needed for its daemon, and %s is %s"
                      cmacs-lattice--needs (cmacs-lattice--program)
                      (or (match-string 1 output) "something else"))))
            (t
             (setq cmacs-lattice--starting
                   (cmacs-lattice--run
                    '("daemon" "start")
                    (lambda (status output)
                      (setq cmacs-lattice--starting nil)
                      (if (/= status 0)
                          (cmacs-lattice--no-daemon output)
                        (setq cmacs-lattice--delay 1)
                        (cmacs-lattice--connect)))))))))))

(defun cmacs-lattice--ensure ()
  "Have a connection, or one on its way."
  (cmacs-lattice--supported)
  (unless (or cmacs-lattice--handle
              (process-live-p cmacs-lattice--starting))
    (setq cmacs-lattice--wanted 'start
          cmacs-lattice--delay 1)
    (cmacs-lattice--connect)))

(defun cmacs-lattice-disconnect ()
  "Leave the lattice daemon, which goes on by itself."
  (interactive)
  (setq cmacs-lattice--wanted nil)
  (when cmacs-lattice--retry
    (cancel-timer cmacs-lattice--retry)
    (setq cmacs-lattice--retry nil))
  (when cmacs-lattice--handle
    (cmacs-lattice--close cmacs-lattice--handle))
  (setq cmacs-lattice--handle nil
        cmacs-lattice--greeted nil
        cmacs-lattice--problem "Disconnected")
  (clrhash cmacs-lattice--pending)
  (cmacs-lattice--changed 'connection))

(defun cmacs-lattice-status ()
  "Return one line about the connection and the account in use."
  (let* ((account (cmacs-lattice-account))
         (state (cdr (assoc account cmacs-lattice--accounts))))
    (cond
     ((not (cmacs-lattice-connected-p))
      (or cmacs-lattice--problem "Connecting to the lattice daemon"))
     ((not cmacs-lattice--loaded) "The lattice daemon is opening its accounts")
     ((null account) "Nobody is signed in: M-x cmacs-lattice-sign-in")
     (t (format "%s (%s%s)" account
                (or (cmacs-lattice--get 'sync_state state) "?")
                (if-let* ((problem (cmacs-lattice--get 'error state)))
                    (concat ": " (cmacs-lattice--one-line problem))
                  ""))))))

;;;; Commands

;;;###autoload
(defun cmacs-lattice ()
  "Show the Matrix rooms, starting the lattice daemon when none runs."
  (interactive)
  (cmacs-lattice--load)
  (cmacs-lattice--ensure)
  (cmacs-lattice-rooms))

(defun cmacs-lattice--load ()
  "Load the whole client: its parts hang on each other's hooks."
  (dolist (part '(rooms chat page security search message room user call
                  game board prefs ai menu))
    (require (intern (format "cmacs-lattice-%s" part)))))

(defun cmacs-lattice-sign-in (homeserver &optional how user provider)
  "Sign in at HOMESERVER.
Interactively, the server is asked first which ways it has.  HOW is
\"password\", \"sso\" or \"oidc\"; USER is for the first, which asks for
the password: it goes to the daemon once, is kept nowhere, and is no
argument because arguments end up in the command history.  PROVIDER is
the id of who confirms who you are, for the second."
  (interactive (list (read-string "Homeserver (a name or https:// address): "
                                  nil nil "matrix.org")))
  (unless (cmacs-lattice-connected-p)
    (user-error "%s" (cmacs-lattice-status)))
  (if (null how) (cmacs-lattice--ask-how homeserver)
    (let ((password (when (equal how "password")
                      (read-passwd "Password: "))))
      (cmacs-lattice-request
       "account.login"
       (list :homeserver homeserver :how how :user user :idp provider
             :password password)
       (lambda (_result error)
         (message "lattice: %s" (if error (plist-get error :message)
                                  "signed in"))))
      (when password (clear-string password)))))

(declare-function cmacs-lattice-sign-in-qr "cmacs-lattice-user" (homeserver))
(defun cmacs-lattice--ask-how (homeserver)
  "Ask HOMESERVER how one can sign in there, then the user, and do it."
  (message "Asking %s..." homeserver)
  (cmacs-lattice-request
   "account.probe" (list :homeserver homeserver)
   (lambda (server error)
     (if error (message "lattice: %s" (plist-get error :message))
       (cmacs-lattice--soon
        (lambda ()
          (let* ((ways
                  (append
                   (when (cmacs-lattice--get 'oidc server)
                     '(("in the browser" "oidc")))
                   (when (cmacs-lattice--get 'password server)
                     '(("with a password" "password")))
                   (when (cmacs-lattice--get 'sso server)
                     (or (mapcar
                          (lambda (provider)
                            (list (format "with %s" (cmacs-lattice--one-line
                                                     (cmacs-lattice--get
                                                      'name provider)))
                                  "sso" (cmacs-lattice--get 'id provider)))
                          (cmacs-lattice--get 'providers server))
                         '(("with single sign-on" "sso"))))
                   (when (cmacs-lattice--get 'qr server)
                     '(("with a QR code and another device" "qr")))))
                 (way (progn
                        (unless ways (user-error "%s has no way of signing in \
that is known here" homeserver))
                        (cdr (assoc (completing-read "Sign in " ways nil t nil
                                                     nil (caar ways))
                                    ways)))))
            (if (equal (car way) "qr") (cmacs-lattice-sign-in-qr homeserver)
              (cmacs-lattice-sign-in
               homeserver (car way)
               (when (equal (car way) "password")
                 (read-string "User name: "))
               (cadr way))))))))))

(defun cmacs-lattice-switch-account (account)
  "Use ACCOUNT, in every lattice client."
  (interactive
   (list (completing-read "Account: " cmacs-lattice--accounts nil t)))
  (setq cmacs-lattice--active account)
  (cmacs-lattice-request "account.activate" (list :account account))
  (cmacs-lattice--changed 'accounts)
  (cmacs-lattice--changed 'rooms))

(defun cmacs-lattice--room-choices ()
  "Return an alist of a label to each room, the last active first."
  (let ((seen (make-hash-table :test #'equal)))
    (mapcar (lambda (room)
              (let* ((name (cmacs-lattice-room-name room))
                     (id (cmacs-lattice--get 'room_id room)))
                (cons (if (gethash name seen) (format "%s <%s>" name id)
                        (puthash name t seen)
                        name)
                      id)))
            (cmacs-lattice-rooms-of (cmacs-lattice-account)))))

;;;###autoload
(defun cmacs-lattice-find-room (room)
  "Open ROOM, an id, chosen by its name."
  (interactive
   (progn
     (cmacs-lattice--load)
     (cmacs-lattice--ensure)
     (let ((choices (cmacs-lattice--room-choices)))
       (unless choices (user-error "%s" (cmacs-lattice-status)))
       (list (cdr (assoc (completing-read
                          "Room: "
                          (lambda (string pred action)
                            (if (eq action 'metadata)
                                '(metadata (display-sort-function . identity))
                              (complete-with-action action choices
                                                    string pred)))
                          nil t)
                         choices))))))
  (require 'cmacs-lattice-chat)
  (cmacs-lattice-open-room room))

(defun cmacs-lattice--made-room (result error)
  "Open the room in RESULT, or say ERROR."
  (if error
      (message "lattice: %s" (plist-get error :message))
    (when-let* ((room (or (cmacs-lattice--get 'room_id result)
                          (cmacs-lattice--get 'room result))))
      (cmacs-lattice--soon #'cmacs-lattice-open-room room))))

(defun cmacs-lattice-join (room)
  "Join ROOM, an alias or an id."
  (interactive (list (read-string "Join (#room:server): ")))
  (require 'cmacs-lattice-chat)
  (cmacs-lattice-request "room.join" (list :room room)
                         #'cmacs-lattice--made-room))

(defun cmacs-lattice-direct (user)
  "Start an encrypted direct chat with USER."
  (interactive (list (read-string "Chat with (@user:server): ")))
  (require 'cmacs-lattice-chat)
  (cmacs-lattice-request "room.create_dm" (list :user_id user :encrypted t)
                         #'cmacs-lattice--made-room))

(provide 'cmacs-lattice)
;;; cmacs-lattice.el ends here
