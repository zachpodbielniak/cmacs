;;; cmacs-clawtilla.el --- Drive a clawtilla agent fleet from cmacs -*- lexical-binding: t; -*-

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

;; The connection layer every other cmacs-clawtilla file sits on: open a
;; link to a daemon, send it frames, and route what it says back.
;;
;; A client, not a daemon.  The normal use is a clawtillad that is
;; already running -- on this machine over its unix socket, or on
;; another one over TCP -- and `cmacs-clawtilla-start-daemon' exists for
;; the case where there is none, deliberately as a command you run
;; rather than something connecting does for you.  Starting a fleet is
;; not a side effect of looking at one.
;;
;; Saved profiles are clawtilla's own `connections.yaml', read through
;; the library rather than parsed here, so a profile added in the GTK
;; client is simply present and the description that hides the token is
;; the library's rather than a second one that could fail to.
;;
;; Everything is asynchronous, and not as a style choice: the library's
;; blocking request turns the caller's main context while it waits, and
;; here that context is the editor's -- under `--gowl' it is also the
;; compositor's, so one slow remote daemon would freeze the desktop.
;; There is no synchronous primitive to reach for by accident.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function cmacs-clawtilla-supported-p "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--default-socket "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--connect-local "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--connect-tcp "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--connect-profile "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--connections "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--saved-connections "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--connections-path "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--request "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--subscribe "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--disconnect "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--close "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--connected-p "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--reconnecting-p "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--set-auto-reconnect "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--cursor "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--link-notice "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--enum "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--ask "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--connection-choice "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--last-connection "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--remember-connection
                  "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--offer-local "cmacs-clawtilla-defuns.c")

(defgroup cmacs-clawtilla nil
  "Drive a clawtilla agent fleet from cmacs."
  :group 'cmacs
  :prefix "cmacs-clawtilla-")

(defcustom cmacs-clawtilla-daemon-program "clawtillad"
  "The daemon binary `cmacs-clawtilla-start-daemon' runs."
  :type 'string
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-auto-reconnect t
  "Whether a dropped connection is retried on its own.

A laptop that suspends or a tailnet that moves takes the link with it,
and the daemon is usually still there when it comes back."
  :type 'boolean
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-resume-last t
  "Whether `cmacs-clawtilla' opens on the daemon this client was last on.

The record is clawtilla's own -- one file every clawtilla client reads
and writes, holding a saved profile's NAME and nothing else -- so the
daemon resumed here is the one the GTK client would resume too.  With
nothing remembered, or with this nil, the answer is the local daemon or
a prompt respectively."
  :type 'boolean
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-request-timeout 120
  "Seconds to wait for a reply before giving up on it; 0 waits for ever.

Only the bookkeeping here gives up.  The frame stays sent, so a reply
that arrives afterwards is discarded rather than mistaken for the
answer to whatever was asked next.  The default is what clawtilla's own
clients wait.  A request that waits for a person, or for an agent and
its homeserver, gets longer: `cmacs-clawtilla--slow-requests'."
  :type 'natnum
  :group 'cmacs-clawtilla)

(defconst cmacs-clawtilla--slow-requests
  '(("connector.await" . 900)
    ("integration.matrix_login_await" . 600)
    ;; The daemon gives the agent three minutes.
    ("matrix.verify.start" . 240)
    ("matrix.verify.bootstrap" . 240)
    ;; A command somebody runs in a computer takes as long as it takes.
    ("computer.exec" . 0))
  "Frame kinds that wait longer than `cmacs-clawtilla-request-timeout'.
Each with its own number of seconds, 0 for no limit.")

(defun cmacs-clawtilla--timeout (kind)
  "Return how many seconds to wait for the reply to KIND, 0 for ever."
  (let ((usual cmacs-clawtilla-request-timeout)
        (slow (alist-get kind cmacs-clawtilla--slow-requests nil nil #'equal)))
    (cond ((null slow) usual)
          ((or (zerop slow) (zerop usual)) 0)
          (t (max slow usual)))))

(defcustom cmacs-clawtilla-display-buffer-function
  #'pop-to-buffer-same-window
  "How a clawtilla buffer is shown.

The default takes over the selected window, because these buffers are
the thing you are doing rather than a reference you glance at: a fleet,
a transcript and an agent's computer all want the whole window, and
`pop-to-buffer' splitting one in two is how you end up reading a
transcript forty columns wide.

Set it to `pop-to-buffer' for the split, or to any function of one
buffer -- `display-buffer' with an entry in `display-buffer-alist' is
the general answer if you want different rules per buffer."
  :type '(choice (const :tag "Take over the window" pop-to-buffer-same-window)
                 (const :tag "Split" pop-to-buffer)
                 (const :tag "Follow display-buffer-alist" display-buffer)
                 function)
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-connect-hook nil
  "Functions called with one connection once its link comes up."
  :type 'hook
  :group 'cmacs-clawtilla)


(defun cmacs-clawtilla-display (buffer)
  "Show BUFFER the way `cmacs-clawtilla-display-buffer-function' says.

Every clawtilla buffer goes through here so there is one knob rather
than one per buffer, and so a buffer added later behaves like the rest
without anybody remembering to make it."
  (funcall cmacs-clawtilla-display-buffer-function buffer)
  buffer)

;;;; The connection object.

(cl-defstruct (cmacs-clawtilla-connection
               (:constructor cmacs-clawtilla--connection-create)
               (:copier nil))
  "One link to one daemon."
  handle
  name
  describe
  local-p
  ;; `connecting', `connected', `disconnected' or `resync'.
  (state 'connecting)
  ;; Whether this link was ever up.  The library cannot tell "never
  ;; reached" from "was there and went away" once it is down, and the
  ;; two have different remedies -- only one of which is on this
  ;; machine -- so the answer is remembered here.
  (ever-connected nil)
  ;; Whether this link was opened from the last-connection record rather
  ;; than named by somebody: libclawt's `remembered'.  It changes what an
  ;; unreachable daemon is described as, and whether the local one is
  ;; offered instead.
  (remembered nil)
  (cursor 0)
  ;; When this link came up.  The unread rule needs it: without it,
  ;; connecting to a fleet marks its whole history unread and the count
  ;; can never be cleared by reading.
  (connected-at 0)
  ;; Caches, refilled from the daemon rather than derived from events.
  (agents nil)
  ;; The linked fleets of `agent.list', as the daemon sent them.
  (fleets-json nil)
  (teams nil)
  (rooms nil)
  ;; The last `notice.list' payload, parsed, and the same payload as the
  ;; text the daemon sent (for the library, which must see it as sent).
  (notices nil)
  (notices-json nil)
  ;; Agents whose notifications are muted, from that payload.
  (muted nil)
  ;; Callbacks waiting on a reply, keyed by nothing: the C layer owns
  ;; correlation.  This is only the timeout bookkeeping.
  (pending 0))

(defvar cmacs-clawtilla-connections nil
  "Every open connection, newest first.")

(defvar-local cmacs-clawtilla-connection nil
  "The connection this buffer belongs to.")

(defun cmacs-clawtilla-buffer (conn name)
  "Return the buffer called NAME for what CONN shows, made if need be.

Two fleets may both have an agent, a room or a page of that name.  The
second one's buffer has the fleet in its name as well, so the two never
share one.  A buffer that a closed link to the same fleet left behind is
taken over."
  (cl-flet ((label (c) (if (cmacs-clawtilla-connection-p c)
                           (or (cmacs-clawtilla-connection-name c) "daemon")
                         (format "%s" c))))
    (let* ((other (concat (string-remove-suffix "*" name)
                          " @ " (label conn) "*"))
           (free (lambda (name)
                   (let* ((buffer (get-buffer name))
                          (owner (and buffer
                                      (buffer-local-value
                                       'cmacs-clawtilla-connection buffer))))
                     (or (null owner) (eq owner conn)
                         (and (not (memq owner cmacs-clawtilla-connections))
                              (equal (label owner) (label conn))))))))
      (with-current-buffer
          (get-buffer-create
           (cond ((funcall free name) name)
                 ((funcall free other) other)
                 (t (generate-new-buffer-name other))))
        (setq-local cmacs-clawtilla-connection conn)
        (current-buffer)))))

(defun cmacs-clawtilla--connection-by-handle (handle)
  "Return the connection whose handle is HANDLE, or nil."
  (seq-find (lambda (conn)
              (equal (cmacs-clawtilla-connection-handle conn) handle))
            cmacs-clawtilla-connections))

(defun cmacs-clawtilla-current ()
  "Return the connection to act on, or signal.

The buffer's own if it has one, otherwise the only one that is open.
With several open and no buffer to say which, asking is better than
picking: acting on the wrong fleet is not something you notice."
  (or cmacs-clawtilla-connection
      (pcase cmacs-clawtilla-connections
        ('nil (user-error "Not connected to a clawtilla daemon; %s"
                          "M-x cmacs-clawtilla-connect"))
        (`(,only) only)
        (_ (cmacs-clawtilla-read-connection "Fleet: ")))))

(defun cmacs-clawtilla-read-connection (prompt)
  "Read one open connection with PROMPT."
  (let* ((names (mapcar (lambda (conn)
                          (cons (cmacs-clawtilla-connection-label conn) conn))
                        cmacs-clawtilla-connections))
         (choice (completing-read prompt names nil t)))
    (cdr (assoc choice names))))

(defun cmacs-clawtilla-connection-label (conn)
  "Return a one-line label for CONN."
  (format "%s (%s)"
          (or (cmacs-clawtilla-connection-name conn) "daemon")
          (pcase (cmacs-clawtilla-connection-state conn)
            ('connected "connected")
            ('connecting "connecting")
            ('resync "resyncing")
            (_ (if (cmacs-clawtilla--reconnecting-p
                    (cmacs-clawtilla-connection-handle conn))
                   "reconnecting"
                 "offline")))))


;;;; JSON.

(defun cmacs-clawtilla--parse (json)
  "Parse JSON into an alist, or nil.

Object keys arrive as symbols, which is what every caller here
expects; a malformed reply is nil rather than an error, because the
only thing that could have produced one is the daemon and there is
nothing a backtrace here would tell anybody."
  (and (stringp json)
       (condition-case nil
           (json-parse-string json :object-type 'alist :array-type 'list
                              :null-object nil :false-object nil)
         (error nil))))

(defun cmacs-clawtilla--encode (payload)
  "Encode PAYLOAD, an alist or plist, as a JSON string.

nil is nil rather than \"{}\": the daemon distinguishes a frame with no
payload from one with an empty object, and so does the reply."
  (cond
   ((null payload) nil)
   ((stringp payload) payload)
   (t (json-serialize (cmacs-clawtilla--as-alist payload)))))

(defun cmacs-clawtilla--as-alist (payload)
  "Return PAYLOAD as an alist whether it arrived as one or as a plist.

Accepting both shapes here rather than at each call site, because a
call site that picks a representation per caller has to enumerate them
and that list is always one short."
  (if (and (consp payload) (consp (car payload)))
      payload
    (cl-loop for (key value) on payload by #'cddr
             collect (cons (if (keywordp key)
                               (intern (substring (symbol-name key) 1))
                             key)
                           value))))

(defun cmacs-clawtilla-get (data &rest path)
  "Walk PATH through DATA, an alist from `cmacs-clawtilla--parse'."
  (let ((node data))
    (dolist (key path node)
      (setq node (cond
                  ((and (listp node) (not (null node))
                        (consp (car node)))
                   (alist-get key node))
                  ((and (listp node) (integerp key)) (nth key node))
                  (t nil))))))


;;;; Requests.

(defun cmacs-clawtilla-request (conn kind &optional payload callback)
  "Send KIND with PAYLOAD on CONN and call CALLBACK with the reply.

CALLBACK receives (DATA ERROR): the reply's payload as an alist, or nil
and a string.  A daemon that answers `ok: false' is an error here even
though the transport succeeded -- a caller that had to check both would
eventually check one.

Returns nil without sending if CONN has no live link, so a command run
against a fleet that went away says so rather than waiting out the
timeout."
  (let ((handle (cmacs-clawtilla-connection-handle conn)))
    (unless (cmacs-clawtilla--connected-p handle)
      (user-error "%s" (cmacs-clawtilla-link-notice conn)))
    (cmacs-clawtilla--request
     handle kind (cmacs-clawtilla--encode payload)
     (lambda (json error)
       (cmacs-clawtilla--handle-reply json error callback))
     (cmacs-clawtilla--timeout kind))))

(defun cmacs-clawtilla-request-secret (conn kind payload callback)
  "Like `cmacs-clawtilla-request', for a PAYLOAD that holds a secret.
Sends KIND on CONN, with CALLBACK for the reply.  The text that was sent
is overwritten here once it is; the strings in PAYLOAD are the caller's
to overwrite."
  (let ((json (cmacs-clawtilla--encode payload)))
    (unwind-protect
        (cmacs-clawtilla-request conn kind json callback)
      (clear-string json))))

(defun cmacs-clawtilla--handle-reply (json error callback)
  "Turn a raw reply into (DATA ERROR) and hand it to CALLBACK."
  (when callback
    (if error
        (funcall callback nil error)
      (let* ((data (cmacs-clawtilla--parse json))
             (ok (cmacs-clawtilla-get data 'ok))
             (message (cmacs-clawtilla-get data 'error)))
        ;; `ok' absent means this is a bare payload rather than a whole
        ;; envelope -- the C layer hands back what the library gave it,
        ;; and eleven handlers answer with no payload at all.
        (if (and (assq 'ok data) (not ok))
            (funcall callback nil (or message "the daemon refused that"))
          (funcall callback (or (cmacs-clawtilla-get data 'payload) data)
                   nil))))))

(defun cmacs-clawtilla-request-raw (conn kind &optional payload callback)
  "Send KIND on CONN and call CALLBACK with the reply as JSON text.

For the one case that matters: anything handed back to C must be the
text the daemon sent, never a re-encoding of the parsed form.  See
`cmacs-clawtilla-member-json' for what goes wrong when it is not.

CALLBACK receives (JSON ERROR)."
  (let ((handle (cmacs-clawtilla-connection-handle conn)))
    (unless (cmacs-clawtilla--connected-p handle)
      (user-error "%s" (cmacs-clawtilla-link-notice conn)))
    (cmacs-clawtilla--request
     handle kind (cmacs-clawtilla--encode payload)
     (lambda (json error) (when callback (funcall callback json error)))
     (cmacs-clawtilla--timeout kind))))

(defun cmacs-clawtilla-member-json (json member)
  "Return MEMBER of the JSON object text JSON, itself as JSON text.

Parsed and re-encoded with the same null and false objects on both
sides, and with arrays as vectors.  Both halves are load-bearing.

The reader everything else uses maps JSON null to nil, and nil
re-encodes as an empty object -- so cutting a member out with it turns
an agent whose team is null into one whose team is an object.  The
fleet tally read exactly that member, and json-glib logged a CRITICAL
on every redraw while the counts on screen stayed right, because they
came from the parsed copy rather than from what was sent back.

Arrays come back as vectors rather than lists because a JSON array of
objects parsed as a list is a list of conses, which `json-serialize'
cannot tell from an alist.  It does not guess, it signals -- inside a
reply callback, where the signal is swallowed and the caller simply
sees nothing."
  (when (stringp json)
    (let* ((faithful (json-parse-string json
                                        :object-type 'alist
                                        :array-type 'array
                                        :null-object :json-null
                                        :false-object :json-false))
           (value (alist-get member faithful)))
      (when value
        (json-serialize value
                        :null-object :json-null
                        :false-object :json-false)))))

(defmacro cmacs-clawtilla-with-reply (spec &rest body)
  "Send a request and run BODY with the reply bound.

SPEC is (VAR CONN KIND [PAYLOAD]).  BODY runs with VAR bound to the
reply payload; an error is reported and BODY does not run.  This is the
shape nearly every caller wants, and writing it out each time is how
one of them ends up ignoring the error argument."
  (declare (indent 1) (debug ((symbolp form form &optional form) body)))
  (pcase-let ((`(,var ,conn ,kind ,payload) spec))
    `(cmacs-clawtilla-request
      ,conn ,kind ,payload
      (lambda (,var err)
        (if err
            (message "clawtilla: %s" err)
          (ignore ,var)
          ,@body)))))


(defmacro cmacs-clawtilla-ask-later (&rest body)
  "Run BODY, which asks the person something, once this reply is dealt with.

A reply is delivered inside a GLib callback, where a prompt is an error
\(`inhibit-interaction'): it would hold up whatever else the daemon has
to say until it was answered.  So a command that must fetch before it
can ask, asks from here."
  (declare (indent 0) (debug (body)))
  `(run-at-time 0 nil #'cmacs-clawtilla--ask-now (lambda () ,@body)))

(defun cmacs-clawtilla--ask-now (function)
  "Call FUNCTION from a timer as a command would be: \\[keyboard-quit] quits it."
  (condition-case err
      (funcall function)
    (quit (message "Quit"))
    (user-error (message "%s" (error-message-string err)))))


;;;; Replies as the daemon sent them.

(defun cmacs-clawtilla-payload-text (json)
  "Return the payload of the reply text JSON, itself as JSON text.

A reply may arrive as the whole envelope or as its bare payload; either
way what comes back is the payload, cut out faithfully (see
`cmacs-clawtilla-member-json') so it can go back to C."
  (let ((parsed (and (stringp json) (cmacs-clawtilla--parse json))))
    (if (and (assq 'ok parsed) (assq 'payload parsed))
        (cmacs-clawtilla-member-json json 'payload)
      json)))

(defun cmacs-clawtilla-request-both (conn kind &optional payload callback)
  "Send KIND on CONN; call CALLBACK with the reply parsed AND as text.

CALLBACK receives (DATA TEXT ERROR): the payload as an alist, the same
payload as the JSON text the daemon sent, or two nils and a string.

For a page that draws from the parsed reply and also asks libclawt
about it.  The two halves want different things: drawing wants alists
with nil for null, and the library wants the reply exactly as sent --
a null re-encoded from the parsed form is an empty object, which the
library reads as a value."
  (cmacs-clawtilla-request-raw
   conn kind payload
   (lambda (json error)
     (when callback
       (if error
           (funcall callback nil nil error)
         (let* ((envelope (cmacs-clawtilla--parse json))
                (text (cmacs-clawtilla-payload-text json)))
           (if (and (assq 'ok envelope) (not (alist-get 'ok envelope)))
               (funcall callback nil nil
                        (or (alist-get 'error envelope)
                            "the daemon refused that"))
             (funcall callback (cmacs-clawtilla--parse text) text nil))))))))

(defun cmacs-clawtilla-faithful (json)
  "Parse the JSON text JSON keeping null, false and arrays distinct.

Objects are alists, arrays are VECTORS, null is `:json-null' and false
is `:json-false' -- the shape `cmacs-clawtilla-faithful-text' turns back
into the same JSON.  nil for anything that does not parse."
  (and (stringp json)
       (condition-case nil
           (json-parse-string json :object-type 'alist :array-type 'array
                              :null-object :json-null
                              :false-object :json-false)
         (error nil))))

(defun cmacs-clawtilla-faithful-get (node &rest path)
  "Walk PATH through NODE, a value from `cmacs-clawtilla-faithful'.

A symbol steps into an object and an integer into an array."
  (dolist (key path node)
    (setq node (cond
                ((and (integerp key) (vectorp node) (< key (length node)))
                 (aref node key))
                ((and (symbolp key) (consp node)) (alist-get key node))
                (t nil)))))

(defun cmacs-clawtilla-faithful-text (node)
  "Return NODE, a value from `cmacs-clawtilla-faithful', as JSON text, or nil."
  (and node (not (eq node :json-null))
       (json-serialize node :null-object :json-null
                       :false-object :json-false)))


;;;; Asking the library.

(defun cmacs-clawtilla--ask-value (value)
  "Return VALUE as JSON text for `cmacs-clawtilla-ask'."
  (cond
   ((and (consp value) (eq (car value) :json))
    ;; Text the daemon sent, spliced in untouched.
    (if (stringp (cdr value)) (cdr value) "null"))
   ((null value) "null")
   ((eq value t) "true")
   ((eq value :false) "false")
   ((stringp value) (json-serialize value))
   ((integerp value) (number-to-string value))
   ((numberp value) (number-to-string (truncate value)))
   ((vectorp value) (json-serialize value :null-object :json-null
                                    :false-object :json-false))
   (t (error "cmacs-clawtilla-ask: cannot send %S" value))))

(defun cmacs-clawtilla-ask (what &rest args)
  "Ask libclawt WHAT and return its answer, a string or nil.

ARGS is a plist of the question's arguments.  A value is a string, an
integer, t, `:false' or nil (JSON null); a vector of such; or
\(:json . TEXT) for JSON text to pass through exactly as it is -- which
is how anything the daemon sent must travel, see
`cmacs-clawtilla-request-both'.

The sentence that comes back is the library's: the same words the GTK
and web clients show, and never spelled out here.  nil in a build whose
C side predates the question."
  (when (fboundp 'cmacs-clawtilla--ask)
    (cmacs-clawtilla--ask
     what
     (concat "{"
             (mapconcat
              #'identity
              (cl-loop for (key value) on args by #'cddr
                       collect (concat
                                (json-serialize
                                 (substring (symbol-name key) 1))
                                ":" (cmacs-clawtilla--ask-value value)))
              ",")
             "}"))))

(defun cmacs-clawtilla-ask-parsed (what &rest args)
  "Ask libclawt WHAT with ARGS and return its JSON answer parsed.

For a question whose answer has more than one part."
  (cmacs-clawtilla--parse (apply #'cmacs-clawtilla-ask what args)))

(defvar cmacs-clawtilla--labels nil
  "The transcript's fixed words, as libclawt gave them once.")

(defun cmacs-clawtilla-label (name)
  "Return the fixed label NAME from libclawt's `message-labels', or nil.

Cached: the answer cannot change inside one process."
  (alist-get name
             (or cmacs-clawtilla--labels
                 (setq cmacs-clawtilla--labels
                       (cmacs-clawtilla-ask-parsed "message-labels")))))

(defun cmacs-clawtilla-time-ago (seconds)
  "Return how long ago the Unix time SECONDS was, in libclawt's words."
  (when (and (numberp seconds) (> seconds 0))
    (cmacs-clawtilla-ask "time-ago" :at (* (truncate seconds) 1000000))))


;;;; Connecting.

(defun cmacs-clawtilla--adopt (handle name describe local-p)
  "Register HANDLE as a connection and return it."
  (let ((conn (cmacs-clawtilla--connection-create
               :handle handle :name name :describe describe
               :local-p local-p)))
    (push conn cmacs-clawtilla-connections)
    (cmacs-clawtilla--set-auto-reconnect handle cmacs-clawtilla-auto-reconnect)
    conn))

(defun cmacs-clawtilla--after-connect (conn error)
  "Finish opening CONN, or report ERROR."
  (cond
   ;; Closed before it answered: nobody is waiting for it.
   ((and conn (not (memq conn cmacs-clawtilla-connections))) nil)
   (error
    (setf (cmacs-clawtilla-connection-state conn) 'disconnected)
    ;; A daemon reached from memory that never answered gets the
    ;; library's own sentence, which says it is the one this client
    ;; was last on -- and the way out, since nobody chose it today.
    (if (and (cmacs-clawtilla-connection-remembered conn)
             (fboundp 'cmacs-clawtilla--offer-local)
             (cmacs-clawtilla--offer-local
              (cmacs-clawtilla-connection-handle conn)
              (cmacs-clawtilla-connection-name conn) nil t))
        (message "clawtilla: %s  (M-x cmacs-clawtilla-use-local)"
                 (or (cmacs-clawtilla-link-notice conn) error))
      (message "clawtilla: %s" error)))
   (t
    (setf (cmacs-clawtilla-connection-state conn) 'connected)
    (setf (cmacs-clawtilla-connection-ever-connected conn) t)
    (setf (cmacs-clawtilla-connection-connected-at conn)
          (truncate (float-time)))
    (cmacs-clawtilla--remember conn)
    ;; Subscribing from 0 asks for everything the daemon still has.  A
    ;; client that has been away does not know what it missed, and the
    ;; daemon answering `resumed: false' is how it finds out.
    (cmacs-clawtilla--subscribe
     (cmacs-clawtilla-connection-handle conn) 0
     (lambda (json err)
       (unless err
         (let ((data (cmacs-clawtilla--parse json)))
           (unless (cmacs-clawtilla-get data 'resumed)
             (cmacs-clawtilla--on-state
              (cmacs-clawtilla-connection-handle conn) "resync"))))))
    (run-hook-with-args 'cmacs-clawtilla-connect-hook conn)
    (message "clawtilla: connected to %s"
             (or (cmacs-clawtilla-connection-name conn) "the daemon")))))

;;;###autoload
(defun cmacs-clawtilla-connect (&optional profile)
  "Connect to a clawtilla daemon.

With no argument, offers the saved profiles from clawtilla's own
connections file plus the local daemon.  PROFILE names a saved one.

This does not start anything.  A daemon that is not running is reported
as not running -- see `cmacs-clawtilla-start-daemon', which is a
separate decision because starting a fleet should not be a side effect
of looking at one."
  (interactive
   (list (let* ((saved (cmacs-clawtilla-saved-profiles))
                (names (append (mapcar (lambda (p)
                                         (format "%s  %s"
                                                 (alist-get 'name p)
                                                 (alist-get 'describe p)))
                                       saved)
                               (list "local  the daemon on this machine"))))
           (car (split-string
                 (completing-read "Connect to: " names nil t) "  " t)))))
  (if (or (null profile) (equal profile "local"))
      (cmacs-clawtilla-connect-local)
    (cmacs-clawtilla-connect-profile profile)))

(defun cmacs-clawtilla-connect-local (&optional socket)
  "Connect to the daemon on this machine, at SOCKET or its default."
  (interactive)
  (let* ((conn nil)
         (handle (cmacs-clawtilla--connect-local
                  socket
                  (lambda (_payload error)
                    (cmacs-clawtilla--after-connect conn error)))))
    (unless handle
      (user-error "Could not open a connection to the local daemon"))
    (setq conn (cmacs-clawtilla--adopt
                handle "local"
                (or socket (cmacs-clawtilla--default-socket)) t))
    conn))

(defun cmacs-clawtilla-connect-profile (name)
  "Connect to the saved profile NAME."
  (interactive (list (completing-read
                      "Profile: "
                      (mapcar (lambda (p) (alist-get 'name p))
                              (cmacs-clawtilla-saved-profiles))
                      nil t)))
  (let* ((profile (seq-find (lambda (p) (equal (alist-get 'name p) name))
                            (cmacs-clawtilla-saved-profiles)))
         (conn nil)
         (handle (cmacs-clawtilla--connect-profile
                  name
                  (lambda (_payload error)
                    (cmacs-clawtilla--after-connect conn error)))))
    (when handle
      (setq conn (cmacs-clawtilla--adopt
                  handle name (alist-get 'describe profile)
                  (eq t (alist-get 'local profile))))
      conn)))

(defun cmacs-clawtilla-connect-remote (host port token &optional tls insecure)
  "Connect to a daemon at HOST and PORT using TOKEN.

TLS non-nil uses TLS; INSECURE non-nil accepts a certificate that does
not validate, which trusts whatever answers on that address."
  (interactive
   (list (read-string "Host: ")
         (read-number "Port: " 8792)
         (read-passwd "Token: ")
         (y-or-n-p "Use TLS? ")
         nil))
  (let* ((conn nil)
         (handle (cmacs-clawtilla--connect-tcp
                  host port token tls insecure
                  (lambda (_payload error)
                    (cmacs-clawtilla--after-connect conn error)))))
    (unless handle
      (user-error "Could not open a connection to %s:%d" host port))
    (setq conn (cmacs-clawtilla--adopt
                handle (format "%s:%d" host port)
                (format "%s:%d" host port) nil))
    conn))

(defun cmacs-clawtilla-saved-profiles ()
  "Return clawtilla's saved connection profiles as alists.

`cmacs-clawtilla--saved-connections' reads the file every clawtilla
client shares; `cmacs-clawtilla--connections' is the list of links THIS
process has open, and is empty before you have connected to anything.
The two names are one word apart and the wrong one fails silently --
an empty list is exactly what somebody with no saved profiles would
see -- so it read as \"cmacs cannot see my machines\"."
  (or (cmacs-clawtilla--parse (cmacs-clawtilla--saved-connections)) nil))

(defun cmacs-clawtilla-link-notice (conn)
  "Return what to tell someone about CONN's link."
  (condition-case nil
      (cmacs-clawtilla--link-notice
       (cmacs-clawtilla-connection-handle conn)
       (cmacs-clawtilla-connection-name conn)
       (cmacs-clawtilla-connection-ever-connected conn)
       (cmacs-clawtilla-connection-remembered conn))
    ;; A build whose primitive predates REMEMBERED takes three.
    (wrong-number-of-arguments
     (cmacs-clawtilla--link-notice
      (cmacs-clawtilla-connection-handle conn)
      (cmacs-clawtilla-connection-name conn)
      (cmacs-clawtilla-connection-ever-connected conn)))))


;;;; The daemon this client was last on.

(defun cmacs-clawtilla--remember (conn)
  "Record CONN as the daemon to resume next time.

By name, in clawtilla's own last-connection file, and only for a saved
profile: the local daemon removes the record (so the next start is
local), and an ad-hoc host and token is not something a name could find
again.  Failing to write it is not worth interrupting a connection that
just worked."
  (when (fboundp 'cmacs-clawtilla--remember-connection)
    (ignore-errors
      (cmacs-clawtilla--remember-connection
       (and (not (cmacs-clawtilla-connection-local-p conn))
            (cmacs-clawtilla-connection-name conn))))))

;;;###autoload
(defun cmacs-clawtilla-resume ()
  "Connect to the daemon this client was last on, else the local one.

Which daemon that is comes from libclawt's `clawt_connection_choose',
the rule every clawtilla client starts by: the saved profile this
client was last switched to, then the local daemon.  A remembered
profile that has since been deleted is not an error -- the local daemon
is used and a sentence says why.

Returns the connection.  If a remembered daemon does not answer,
`cmacs-clawtilla-use-local' is the way out."
  (interactive)
  (unless (fboundp 'cmacs-clawtilla--connection-choice)
    (user-error "This build cannot resume; M-x cmacs-clawtilla-connect"))
  (let* ((choice (cmacs-clawtilla--parse (cmacs-clawtilla--connection-choice)))
         (notice (alist-get 'notice choice))
         (conn (if (eq t (alist-get 'local choice))
                   (cmacs-clawtilla-connect-local)
                 (cmacs-clawtilla-connect-profile (alist-get 'name choice)))))
    (when (stringp notice) (message "clawtilla: %s" notice))
    (when conn
      (setf (cmacs-clawtilla-connection-remembered conn)
            (eq t (alist-get 'from_last choice))))
    conn))

(defun cmacs-clawtilla-use-local ()
  "Give up on a remembered daemon that does not answer and use the local one.

Forgets the record too, so the next start is local as well."
  (interactive)
  (dolist (conn (copy-sequence cmacs-clawtilla-connections))
    (when (and (cmacs-clawtilla-connection-remembered conn)
               (not (cmacs-clawtilla-connection-ever-connected conn)))
      (cmacs-clawtilla-disconnect conn)))
  (when (fboundp 'cmacs-clawtilla--remember-connection)
    (ignore-errors (cmacs-clawtilla--remember-connection nil)))
  (cmacs-clawtilla-connect-local))

(defun cmacs-clawtilla-status (&optional conn)
  "Report what CONN's daemon says about itself.

Two counts of agents, and they mean different things: how many the
configuration declares, and how many have a link dialled in right now.
An agent that is configured and not connected is the ordinary case, so
a client showing only one of them reports either a fleet that is always
broken or one that is always fine."
  (interactive)
  (let ((conn (or conn (cmacs-clawtilla-current))))
    (cmacs-clawtilla-request
     conn "control.status" nil
     (lambda (data err)
       (if err
           (message "clawtilla: %s" err)
         (message "clawtilla %s: %s configured, %s connected, %s client%s%s"
                  (cmacs-clawtilla-get data 'version)
                  (cmacs-clawtilla-get data 'agents)
                  (cmacs-clawtilla-get data 'connected)
                  (cmacs-clawtilla-get data 'clients)
                  (if (eql 1 (cmacs-clawtilla-get data 'clients)) "" "s")
                  (if (eq t (cmacs-clawtilla-get data 'hold 'held))
                      "; fleet held" "")))))))

(defun cmacs-clawtilla-disconnect (&optional conn)
  "Close CONN and forget it."
  (interactive)
  (let* ((conn (or conn (cmacs-clawtilla-current)))
         (handle (cmacs-clawtilla-connection-handle conn)))
    (cmacs-clawtilla--set-auto-reconnect handle nil)
    (cmacs-clawtilla--disconnect handle)
    (cmacs-clawtilla--close handle)
    (setq cmacs-clawtilla-connections
          (delq conn cmacs-clawtilla-connections))
    (message "clawtilla: disconnected")))


;;;; Events.

(defvar cmacs-clawtilla-event-hook nil
  "Functions called with (CONNECTION KIND DATA) for each daemon event.

Separate from the C-level `cmacs-clawtilla-event-functions' so handlers
here see a connection object and parsed data rather than a handle and a
string.")

(defvar cmacs-clawtilla-state-hook nil
  "Functions called with (CONNECTION STATE) when a link changes.")

(defun cmacs-clawtilla-event-seconds (event)
  "Return EVENT's timestamp in Unix SECONDS.

The daemon stamps events in MICROSECONDS.  Everything that reads one --
the alert tier, the unread rule, every label -- works in seconds, and
feeding it microseconds does not fail: it produces a date about fifty
thousand years from now, which reads as \"newer than everything\" and is
never wrong in a way anybody notices."
  (let ((ts (or (alist-get 'ts event) (alist-get 'timestamp event) 0)))
    (if (> ts 100000000000)             ;far beyond any plausible seconds
        (/ ts 1000000)
      ts)))

(defun cmacs-clawtilla-event-subject (event)
  "Return what EVENT is about: a room, an agent or a task.

The member is `subject', not `room' -- one field naming whichever kind
of thing the event concerns."
  (alist-get 'subject event))

(defun cmacs-clawtilla-event-detail (event key)
  "Return KEY from EVENT's `detail', which is where its payload lives."
  (alist-get key (alist-get 'detail event)))

(defun cmacs-clawtilla--on-event (handle kind json)
  "Route a daemon event on HANDLE of KIND carrying JSON."
  (when-let* ((conn (cmacs-clawtilla--connection-by-handle handle)))
    (setf (cmacs-clawtilla-connection-cursor conn)
          (cmacs-clawtilla--cursor handle))
    (run-hook-with-args 'cmacs-clawtilla-event-hook conn kind
                        (cmacs-clawtilla--parse json))))

(defun cmacs-clawtilla--on-state (handle state)
  "Note that HANDLE's link moved to STATE."
  (when-let* ((conn (cmacs-clawtilla--connection-by-handle handle)))
    (let ((sym (intern state)))
      (setf (cmacs-clawtilla-connection-state conn) sym)
      (when (eq sym 'connected)
        (setf (cmacs-clawtilla-connection-ever-connected conn) t))
      (run-hook-with-args 'cmacs-clawtilla-state-hook conn sym)
      ;; The link is up; what is missing is the events of the gap.  Once
      ;; everything drawn from them has been asked for again, the state
      ;; is connected -- nothing else would ever say so.
      (when (and (eq sym 'resync)
                 (eq (cmacs-clawtilla-connection-state conn) 'resync))
        (setf (cmacs-clawtilla-connection-state conn) 'connected)
        (cmacs-clawtilla--refetch conn)))))

(defun cmacs-clawtilla--refetch (conn)
  "Have every buffer of CONN ask the daemon again for what it shows."
  (when (fboundp 'cmacs-clawtilla-notices-refresh)
    (cmacs-clawtilla-notices-refresh conn))
  (dolist (buffer (buffer-list))
    (when (and (buffer-live-p buffer)
               (eq conn (buffer-local-value 'cmacs-clawtilla-connection
                                            buffer)))
      (with-current-buffer buffer
        (when (bound-and-true-p cmacs-clawtilla-refresh-function)
          (with-demoted-errors "clawtilla: %S"
            (funcall cmacs-clawtilla-refresh-function)))))))

(add-hook 'cmacs-clawtilla-event-functions #'cmacs-clawtilla--on-event)
(add-hook 'cmacs-clawtilla-state-functions #'cmacs-clawtilla--on-state)


;;;; Enumerations.

(defvar cmacs-clawtilla--enum-cache (make-hash-table :test 'equal))

(defun cmacs-clawtilla-enum (family)
  "Return the values libclawt enumerates for FAMILY.

Asked for, never written down: clawtilla's `make parity' fails a client
that spells any of these values out, because holding a copy of the list
is what lets a client disagree with it.  Cached because the answer
cannot change inside one process."
  (or (gethash family cmacs-clawtilla--enum-cache)
      (puthash family
               (cmacs-clawtilla--parse (cmacs-clawtilla--enum family))
               cmacs-clawtilla--enum-cache)))

(defun cmacs-clawtilla-enum-nicks (family)
  "Return just the nicks of FAMILY."
  (mapcar (lambda (entry) (alist-get 'nick entry))
          (cmacs-clawtilla-enum family)))


;;;; Running a daemon.

(defvar cmacs-clawtilla--daemon-process nil
  "The daemon `cmacs-clawtilla-start-daemon' started, if any.")

;;;###autoload
(defun cmacs-clawtilla-start-daemon (&optional config)
  "Start a clawtilla daemon from inside cmacs, using CONFIG.

Deliberately a command and not something `cmacs-clawtilla-connect'
does for you.  The usual arrangement is a daemon that outlives the
editor -- started by systemd, or already running for the GTK client --
and a fleet quietly starting because somebody opened a buffer is both
surprising and expensive: agents have computers, and starting one
builds a container or boots a VM.

The process is bound to this Emacs.  Quitting the editor stops the
fleet, which is the other reason this is not the normal path."
  (interactive)
  (when (process-live-p cmacs-clawtilla--daemon-process)
    (user-error "A clawtilla daemon started from here is already running"))
  (unless (executable-find cmacs-clawtilla-daemon-program)
    (user-error "No %s on PATH" cmacs-clawtilla-daemon-program))
  (let ((buffer (get-buffer-create "*clawtilla daemon*")))
    (setq cmacs-clawtilla--daemon-process
          (make-process
           :name "clawtillad"
           :buffer buffer
           :command (append (list cmacs-clawtilla-daemon-program
                                  "--foreground")
                            (when config (list "--config" config)))
           :noquery nil
           :sentinel #'cmacs-clawtilla--daemon-sentinel))
    (message "clawtilla: daemon starting; %s"
             "M-x cmacs-clawtilla-connect when it is up")
    cmacs-clawtilla--daemon-process))

(defun cmacs-clawtilla--daemon-sentinel (process event)
  "Report that the daemon PROCESS ended with EVENT."
  (unless (process-live-p process)
    (message "clawtilla: daemon %s" (string-trim event))))

(defun cmacs-clawtilla-stop-daemon ()
  "Stop the daemon started by `cmacs-clawtilla-start-daemon'.

Only that one.  A daemon somebody else started -- systemd, a terminal,
the GTK client -- is not this command's to stop, and stopping a fleet
you did not start is not a mistake you can take back."
  (interactive)
  (unless (process-live-p cmacs-clawtilla--daemon-process)
    (user-error "No daemon was started from here"))
  (interrupt-process cmacs-clawtilla--daemon-process))

(provide 'cmacs-clawtilla)

;;; cmacs-clawtilla.el ends here
