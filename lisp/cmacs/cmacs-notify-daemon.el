;;; cmacs-notify-daemon.el --- A notification daemon inside Emacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; cmacs ships three things that send desktop notifications and, under
;; gowl, nothing that receives them.  `cmacs-notify' calls
;; org.freedesktop.Notifications over D-Bus; `cmacs-brigade-notify' and
;; podomation's cmacs module both shell out to notify-send, which is
;; the same D-Bus client by another route.  In a GNOME session GNOME
;; Shell owns that name.  In a gowl session nothing does, so all three
;; fail silently -- including gnuseye's `critical' alerts and the
;; brigade's away digest, which exists precisely to reach you when you
;; are not looking.
;;
;; This claims the name and implements the freedesktop specification,
;; so every libnotify application works too.
;;
;; The design is the one only this stack can build: a notification is
;; an entry in an Org buffer, not a toast that vanishes.  History is
;; searchable, foldable, exportable and survives the notification's
;; timeout; the echo area gets the transient part.  A notification's
;; actions are buttons in that buffer, so "reply" or "open" on a
;; message from any application is a keypress in Emacs.
;;
;; It will not take the name from an existing owner.  Under GNOME,
;; enabling this is a no-op with a message saying who has it.

;;; Code:

(require 'dbus)
(require 'cl-lib)
(require 'subr-x)
;; The history buffer derives from Org, so Org is a hard requirement
;; here rather than something the mode pulls in when first shown: a
;; notification can arrive before anyone looks at the buffer.
(require 'org)

(defgroup cmacs-notify-daemon nil
  "A freedesktop notification daemon implemented in Emacs."
  :group 'cmacs
  :prefix "cmacs-notify-daemon-")

(defconst cmacs-notify-daemon-service "org.freedesktop.Notifications"
  "The well-known name a notification daemon owns.")

(defconst cmacs-notify-daemon-path "/org/freedesktop/Notifications"
  "The object path the specification requires.")

(defconst cmacs-notify-daemon-interface "org.freedesktop.Notifications"
  "The interface name, which the specification makes equal to the service.")

(defconst cmacs-notify-daemon-spec-version "1.2"
  "The version of the freedesktop notification specification implemented.")

;;; Customization

(defcustom cmacs-notify-daemon-buffer "*notifications*"
  "Buffer holding notification history."
  :type 'string
  :group 'cmacs-notify-daemon)

(defcustom cmacs-notify-daemon-history-limit 200
  "Number of notifications kept in history.
Older ones are dropped from `cmacs-notify-daemon-history' and from the
history buffer when it is next rendered."
  :type 'integer
  :group 'cmacs-notify-daemon)

(defcustom cmacs-notify-daemon-default-timeout 5000
  "Milliseconds a notification stays active when the sender asks for the
daemon's default (an expire timeout of -1).

Expiry only closes the notification and emits NotificationClosed; the
history entry stays.  That is the point of keeping history in a buffer
rather than a toast stack."
  :type 'integer
  :group 'cmacs-notify-daemon)

(defcustom cmacs-notify-daemon-echo t
  "When non-nil, show each arriving notification in the echo area."
  :type 'boolean
  :group 'cmacs-notify-daemon)

(defcustom cmacs-notify-daemon-echo-urgencies '(normal critical)
  "Urgencies that reach the echo area when `cmacs-notify-daemon-echo'.
Low-urgency notifications are usually chatter -- a track change, a
finished download -- and still land in history."
  :type '(repeat symbol)
  :group 'cmacs-notify-daemon)

(defcustom cmacs-notify-daemon-pop-to-buffer-urgencies '(critical)
  "Urgencies that additionally display the history buffer on arrival.
Critical notifications are the ones a specification says must not be
missed, and an echo-area line can be missed.

The buffer is not displayed when a function on
`cmacs-notify-daemon-displayed-elsewhere-functions' says another
surface already showed the notification: under gowl the bar's toast is
that surface, and a split in the selected window on top of it only
rearranges the editor behind the user's back."
  :type '(repeat symbol)
  :group 'cmacs-notify-daemon)

(defvar cmacs-notify-daemon-displayed-elsewhere-functions nil
  "Abnormal hook asked whether a notification was shown on another surface.
Each function is called with the notification plist and returns
non-nil when it put the notification in front of the user somewhere
that cannot be missed -- an on-screen toast, say.  The first non-nil
answer stops the history buffer being displayed for
`cmacs-notify-daemon-pop-to-buffer-urgencies'; the echo, the history,
the log and `cmacs-notify-daemon-functions' are unaffected.

A function here must be cheap and must not signal: it runs on every
notification that would otherwise pop the buffer.  An error is treated
as \"not shown\", so a broken surface falls back to the buffer rather
than to silence.")

(defcustom cmacs-notify-daemon-log-file nil
  "Org file each notification is appended to, or nil for no file log.
The in-memory history is capped; a file is not, so set this when you
want notifications to outlive the session."
  :type '(choice (const :tag "No file log" nil) file)
  :group 'cmacs-notify-daemon)

(defcustom cmacs-notify-daemon-dnd nil
  "Non-nil while Do Not Disturb is on.

Suppresses the interrupting halves --- the echo and the pop-to-buffer
--- and nothing else.  Notifications keep arriving, keep being
recorded, keep being logged and keep reaching
`cmacs-notify-daemon-functions', because the backlog is the point of
the mode rather than a side effect of it.

`cmacs-notify-daemon-dnd-allow-rules' names what still gets through."
  :type 'boolean
  :group 'cmacs-notify-daemon)

(defcustom cmacs-notify-daemon-discard-rules nil
  "Rules for notifications to drop entirely.

Each rule is a plist of field regexps, any of :app, :summary, :body and
:urgency.  A notification matching EVERY field named in a rule matches
that rule, and matching ANY rule discards it: it is not recorded, not
echoed, and never reaches `cmacs-notify-daemon-functions'.  Matching is
case-insensitive.

    (setq cmacs-notify-daemon-discard-rules
          \='((:app \"^Spotify$\")
            (:summary \"backup\" :urgency low)))

Discarding is not the same as Do Not Disturb: a discarded notification
is gone in both modes, which is the point -- it is for the sender that
is never worth hearing from, not for the hour you do not want to be
interrupted."
  :type '(repeat plist)
  :group 'cmacs-notify-daemon)

(defcustom cmacs-notify-daemon-dnd-allow-rules nil
  "Rules for notifications that interrupt even during Do Not Disturb.

Same shape as `cmacs-notify-daemon-discard-rules'.  Everything else is
recorded silently while the mode is on, so nothing is lost -- only the
interruption is suppressed.

An allow list is what keeps the mode usable.  A Do Not Disturb that
hides absolutely everything is one people switch off and never switch
back on."
  :type '(repeat plist)
  :group 'cmacs-notify-daemon)

(defcustom cmacs-notify-daemon-functions nil
  "Hook run with one argument, the plist of an arriving notification.
Keys are :id, :app, :summary, :body, :urgency, :icon, :actions,
:hints, :timeout and :time.  Run before the notification is displayed,
so a function here can act on it -- speak it, print it, forward it --
without waiting for the user."
  :type 'hook
  :group 'cmacs-notify-daemon)

;;; State

(defvar cmacs-notify-daemon--registered nil
  "Non-nil when the service name is currently held by this Emacs.")

(defvar cmacs-notify-daemon--objects nil
  "Registration objects returned by `dbus-register-method', for release.")

(defvar cmacs-notify-daemon--next-id 1
  "Next notification id to hand out.
The specification requires a non-zero unsigned 32-bit value.")

(defvar cmacs-notify-daemon-history nil
  "List of notification plists, newest first.")

(defvar cmacs-notify-daemon--active (make-hash-table :test #'eql)
  "Live notifications by id, mapping to their expiry timer or nil.
A notification leaves this table when it expires, is dismissed, or is
closed by its sender; its history entry stays.")

;;; Helpers

(defun cmacs-notify-daemon--urgency (hints)
  "Return the urgency symbol carried by HINTS, defaulting to `normal'.
The hint is a byte: 0 low, 1 normal, 2 critical."
  (let ((raw (cadr (assoc "urgency" hints))))
    ;; The value arrives wrapped as a variant, which dbus.el unwraps to
    ;; a one-element list, and different senders send it as a byte or
    ;; as an integer.  Reduce whatever arrives to a number.
    (while (and (consp raw) raw) (setq raw (car raw)))
    (pcase raw
      (0 'low)
      (2 'critical)
      (_ 'normal))))

(defun cmacs-notify-daemon--hint (hints key)
  "Return the scalar value of HINTS entry KEY, unwrapping variants."
  (let ((raw (cadr (assoc key hints))))
    (while (and (consp raw) raw) (setq raw (car raw)))
    raw))

(defun cmacs-notify-daemon--parse-actions (actions)
  "Turn the flat ACTIONS array into a list of (KEY . LABEL).
The specification sends them as alternating key and label strings.  An
odd-length array is malformed; the trailing key is dropped rather than
consing a nil label onto it."
  (let (out)
    (while (and actions (cdr actions))
      (push (cons (car actions) (cadr actions)) out)
      (setq actions (cddr actions)))
    (nreverse out)))

(defun cmacs-notify-daemon--find (id)
  "Return the history entry for notification ID, or nil."
  (cl-find id cmacs-notify-daemon-history
           :key (lambda (n) (plist-get n :id))))

;;; Emitting the specification's signals

(defun cmacs-notify-daemon--emit-closed (id reason)
  "Emit NotificationClosed for ID with REASON.
REASON is 1 expired, 2 dismissed by the user, 3 closed by a
CloseNotification call, 4 undefined."
  (ignore-errors
    (dbus-send-signal
     :session nil cmacs-notify-daemon-path
     cmacs-notify-daemon-interface "NotificationClosed"
     :uint32 id :uint32 reason)))

(defun cmacs-notify-daemon--emit-action (id key)
  "Emit ActionInvoked for notification ID with action KEY."
  (ignore-errors
    (dbus-send-signal
     :session nil cmacs-notify-daemon-path
     cmacs-notify-daemon-interface "ActionInvoked"
     :uint32 id :string key)))

;;; Closing

(defun cmacs-notify-daemon--close (id reason)
  "Close notification ID with REASON, cancelling any expiry timer.

Idempotent: closing an already-closed notification emits nothing, so a
sender that calls CloseNotification on one the user already dismissed
does not get a second signal.

Presence is tested with an explicit default rather than by the stored
value, because a notification that never expires is stored with a nil
timer -- and nil is exactly what an absent key would look like."
  (let ((entry (gethash id cmacs-notify-daemon--active 'missing)))
    (unless (eq entry 'missing)
      (when (timerp entry) (cancel-timer entry))
      (remhash id cmacs-notify-daemon--active)
      (cmacs-notify-daemon--emit-closed id reason))))

;;; Rendering

(defvar cmacs-notify-daemon-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'cmacs-notify-daemon-refresh)
    (define-key map (kbd "d") #'cmacs-notify-daemon-dismiss-at-point)
    (define-key map (kbd "a") #'cmacs-notify-daemon-invoke-action-at-point)
    (define-key map (kbd "k") #'cmacs-notify-daemon-clear)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `cmacs-notify-daemon-mode'.")

(define-derived-mode cmacs-notify-daemon-mode org-mode "Notifications"
  "Major mode for the notification history buffer.

Derived from Org so the history is foldable, searchable and
exportable, which a toast stack is not.  Each notification is a
headline; its actions are listed under it and can be invoked with
\\[cmacs-notify-daemon-invoke-action-at-point], which sends
ActionInvoked back to the application that sent it."
  (setq buffer-read-only t)
  (setq-local org-startup-folded nil))

;; Any program on the session bus may send a notification, and web pages
;; send them through a browser.  So everything in one -- names, summary,
;; body, action keys and labels -- is somebody else's text going into an
;; Org buffer and, with `cmacs-notify-daemon-log-file', into an Org file.
;; It may be read there; it may not become a link that runs Lisp or a
;; shell command, a source block, a keyword, a headline or a file-local
;; variable.

(defconst cmacs-notify-daemon--dangerous-link-types
  '("elisp" "shell" "file" "file+sys" "file+emacs" "help" "id" "info"
    "attachment" "doi" "widget")
  "Link types broken up in notification text even when Org has not loaded them.
The log file may be opened later by an Emacs that has.")

(defconst cmacs-notify-daemon--safe-link-types '("http" "https" "mailto")
  "Link types a notification's text may carry as live links.")

(defun cmacs-notify-daemon--inert (text)
  "Return TEXT, from a notification, with nothing Org would act on.
Addresses of `cmacs-notify-daemon--safe-link-types' stay links.  The
rest reads the same: what is active is broken with a zero-width space,
which is Org's own way of escaping."
  (let ((types (cl-set-difference
                (cl-union cmacs-notify-daemon--dangerous-link-types
                          (org-link-types) :test #'equal)
                cmacs-notify-daemon--safe-link-types :test #'equal)))
    ;; In a buffer, because the text can be as long as its sender likes.
    (with-temp-buffer
      (insert (substring-no-properties
               (if (stringp text) text (format "%s" (or text "")))))
      (setq case-fold-search t)
      (pcase-dolist
          (`(,regexp . ,with)
           ;; Control characters, and the invisible ones that reorder text.
           '(("\r\n?" . "\n")
             ("[\0-\10\13-\37\177\u0080-\u009f\u2028-\u202e\u2066-\u2069]"
              . "")))
        (goto-char (point-min))
        (while (re-search-forward regexp nil t)
          (replace-match with t t)))
      ;; Group 1 of each is the place to break it.
      (dolist (regexp
               `(,(concat "\\(?:^\\|[^[:alnum:]]\\)" (regexp-opt types)
                          "\\(:\\)")    ; elisp:(...)
                 "\\[\\(\\[\\)"         ; [[link]]
                 "%\\(%(\\)"            ; %%(diary sexp)
                 "{\\({{\\)"            ; {{{macro}}}
                 "\\(?:src\\|call\\)\\(_\\)" ; src_LANG{}, call_NAME()
                 "-\\(\\*-\\)"          ; -*- file variables -*-
                 "local\\( variables:\\)"
                 ;; What Org reads at the start of a line: a headline, a
                 ;; keyword or block, a drawer or property, a table.
                 "^[ \t]*\\([*#:|]\\)"))
        (goto-char (point-min))
        (while (re-search-forward regexp nil t)
          (goto-char (match-beginning 1))
          (insert #x200b)))
      (buffer-string))))

(defun cmacs-notify-daemon--line (text)
  "Return TEXT, from a notification, as one inert line."
  (string-trim (replace-regexp-in-string
                "[ \t\n\r\f\v]+" " "
                (cmacs-notify-daemon--inert text))))

(defun cmacs-notify-daemon--label (text)
  "Return TEXT, an action's label, for the description of an Org link."
  (let ((label (subst-char-in-string
                ?\[ ?\( (subst-char-in-string
                         ?\] ?\) (cmacs-notify-daemon--line text)))))
    (if (string-empty-p label) "Action" label)))

(defun cmacs-notify-daemon--entry-string (n)
  "Render notification plist N as an Org entry.
An action's link names it by its position, never by its key: the link is
Lisp, and the key is the sender's text."
  (let* ((urg (plist-get n :urgency))
         (actions (plist-get n :actions))
         (body (plist-get n :body))
         (id (plist-get n :id)))
    (concat
     (format "* %s%s\n"
             (cmacs-notify-daemon--line (plist-get n :summary))
             (pcase urg
               ('critical "  :critical:")
               ('low      "  :low:")
               (_         "")))
     ":PROPERTIES:\n"
     (format ":ID-NUM:   %d\n" id)
     (format ":APP:      %s\n"
             (cmacs-notify-daemon--line (plist-get n :app)))
     (format ":URGENCY:  %s\n" urg)
     (format ":TIME:     %s\n"
             (format-time-string "%Y-%m-%dT%H:%M:%S%z" (plist-get n :time)))
     (if (gethash id cmacs-notify-daemon--active)
         ":STATE:    active\n"
       ":STATE:    closed\n")
     ":END:\n"
     (if (and body (not (string-empty-p body)))
         (concat (cmacs-notify-daemon--inert body) "\n")
       "")
     (if actions
         (concat "\n"
                 (mapconcat
                  (let ((i -1))
                    (lambda (a)
                      (format "  - [[elisp:(cmacs-notify-daemon-invoke-action %d %d)][%s]]"
                              id (setq i (1+ i))
                              (cmacs-notify-daemon--label (cdr a)))))
                  actions "\n")
                 "\n")
       "")
     "\n")))

(defun cmacs-notify-daemon-refresh ()
  "Re-render the notification history buffer."
  (interactive)
  (with-current-buffer (get-buffer-create cmacs-notify-daemon-buffer)
    (unless (derived-mode-p 'cmacs-notify-daemon-mode)
      (cmacs-notify-daemon-mode))
    (let ((inhibit-read-only t)
          (line (line-number-at-pos)))
      (erase-buffer)
      (if (null cmacs-notify-daemon-history)
          (insert "#+title: Notifications\n\nNothing yet.\n")
        (insert "#+title: Notifications\n\n")
        (dolist (n cmacs-notify-daemon-history)
          (insert (cmacs-notify-daemon--entry-string n))))
      (goto-char (point-min))
      (forward-line (1- line)))
    (current-buffer)))

;;;###autoload
(defun cmacs-notify-daemon-history-buffer ()
  "Show the notification history."
  (interactive)
  (pop-to-buffer (cmacs-notify-daemon-refresh)))

(defun cmacs-notify-daemon--id-at-point ()
  "Return the notification id of the entry at point, or nil."
  (save-excursion
    (when (or (org-at-heading-p) (org-back-to-heading t))
      (let ((v (org-entry-get (point) "ID-NUM")))
        (and v (string-to-number v))))))

(defun cmacs-notify-daemon-dismiss-at-point ()
  "Close the notification at point as dismissed by the user."
  (interactive)
  (let ((id (cmacs-notify-daemon--id-at-point)))
    (unless id (user-error "No notification at point"))
    ;; Reason 2 is the specification's "dismissed by the user", which
    ;; is what an application distinguishes from a timeout when
    ;; deciding whether to send the same thing again.
    (cmacs-notify-daemon--close id 2)
    (cmacs-notify-daemon-refresh)))

(defun cmacs-notify-daemon-invoke-action (id key)
  "Send ActionInvoked for notification ID and action KEY.
KEY is the action's key, or its position among the notification's
actions, counted from 0, which is what the links in the history use."
  (when (integerp key)
    (setq key (or (car (nth key (plist-get (cmacs-notify-daemon--find id)
                                           :actions)))
                  (user-error "Notification %d has no such action any more"
                              id))))
  (cmacs-notify-daemon--emit-action id key)
  (message "Sent action %s for notification %d"
           (cmacs-notify-daemon--line key) id))

(defun cmacs-notify-daemon-invoke-action-at-point ()
  "Invoke one of the actions on the notification at point."
  (interactive)
  (let* ((id (cmacs-notify-daemon--id-at-point))
         (n (and id (cmacs-notify-daemon--find id)))
         (actions (and n (plist-get n :actions))))
    (unless id (user-error "No notification at point"))
    (unless actions (user-error "That notification has no actions"))
    (let* ((choice (completing-read "Action: " (mapcar #'cdr actions) nil t))
           (key (car (cl-find choice actions :key #'cdr :test #'equal))))
      (cmacs-notify-daemon-invoke-action id key))))

(defun cmacs-notify-daemon-clear ()
  "Clear notification history.
Active notifications are closed first, so their senders are told."
  (interactive)
  (maphash (lambda (id _timer) (cmacs-notify-daemon--close id 2))
           (copy-hash-table cmacs-notify-daemon--active))
  (setq cmacs-notify-daemon-history nil)
  (cmacs-notify-daemon-refresh))

;;; Delivery

(defun cmacs-notify-daemon--echo (n)
  "Show notification N in the echo area."
  (let ((body (plist-get n :body))
        (app (cmacs-notify-daemon--line (plist-get n :app))))
    (message "%s%s%s"
             (if (string-empty-p app) "" (format "[%s] " app))
             (cmacs-notify-daemon--line (plist-get n :summary))
             (if (and body (not (string-empty-p body)))
                 (concat " — " (cmacs-notify-daemon--line
                              (car (split-string body "\n" t))))
               ""))))

(defun cmacs-notify-daemon--rule-matches-p (rule n)
  "Non-nil when notification N satisfies every field named in RULE."
  (let ((ok t)
        (tail rule))
    (while (and ok tail)
      (let* ((key (car tail))
             (want (cadr tail))
             (have (plist-get n key)))
        (setq ok
              (cond
               ;; :urgency is a symbol, compared as one.  A regexp
               ;; against `low' would be a surprise.
               ((eq key :urgency) (eq want have))
               ((null want) t)
               ((not (stringp have)) nil)
               (t (let ((case-fold-search t))
                    (and (string-match-p want have) t))))))
      (setq tail (cddr tail)))
    ok))

(defun cmacs-notify-daemon-matches-p (rules n)
  "Non-nil when notification N matches any rule in RULES.
A malformed rule is reported and skipped rather than aborting delivery:
a broken filter must not cost you the notification it failed to
classify."
  (catch 'hit
    (dolist (rule rules nil)
      (condition-case err
          (when (cmacs-notify-daemon--rule-matches-p rule n)
            (throw 'hit t))
        (error (message "cmacs-notify-daemon: bad rule %S: %s"
                        rule (error-message-string err)))))))

(defun cmacs-notify-daemon--log-to-file (n)
  "Append notification N to `cmacs-notify-daemon-log-file'."
  (when cmacs-notify-daemon-log-file
    (condition-case err
        (let ((file (expand-file-name cmacs-notify-daemon-log-file)))
          (make-directory (file-name-directory file) t)
          (with-temp-buffer
            (insert (cmacs-notify-daemon--entry-string n))
            (write-region (point-min) (point-max) file t 'silent)))
      ;; A failing log must not take the daemon down with it: the
      ;; notification still has to be delivered.
      (error (message "cmacs-notify-daemon: log failed: %s"
                      (error-message-string err))))))

(defun cmacs-notify-daemon--deliver (n)
  "Record and display notification N.
Discarded notifications return before anything at all is done with
them: not recorded, not logged, not passed to the hook."
  (unless (cmacs-notify-daemon-matches-p
           cmacs-notify-daemon-discard-rules n)
    (cmacs-notify-daemon--deliver-1 n)))

(defun cmacs-notify-daemon--deliver-1 (n)
  "Record and display notification N, which has survived the filters."
  (let* ((urg (plist-get n :urgency))
         ;; Do Not Disturb suppresses the INTERRUPTION only.  The
         ;; notification is still recorded, logged and handed to the
         ;; hook, because the backlog is the whole point of the mode.
         (quiet (and cmacs-notify-daemon-dnd
                     (not (cmacs-notify-daemon-matches-p
                           cmacs-notify-daemon-dnd-allow-rules n)))))
    (push n cmacs-notify-daemon-history)
    (when (> (length cmacs-notify-daemon-history)
             cmacs-notify-daemon-history-limit)
      (setcdr (nthcdr (1- cmacs-notify-daemon-history-limit)
                      cmacs-notify-daemon-history)
              nil))
    (cmacs-notify-daemon--log-to-file n)
    ;; Hook first, so a consumer can act before the user is told.
    ;; Errors in a hook function must not stop delivery.
    (dolist (fn cmacs-notify-daemon-functions)
      (condition-case err
          (funcall fn n)
        (error (message "cmacs-notify-daemon: hook %s failed: %s"
                        fn (error-message-string err)))))
    (when (get-buffer cmacs-notify-daemon-buffer)
      (cmacs-notify-daemon-refresh))
    (when (and cmacs-notify-daemon-echo (not quiet)
               (memq urg cmacs-notify-daemon-echo-urgencies))
      (cmacs-notify-daemon--echo n))
    ;; The pop is the last resort for a notification that must not be
    ;; missed.  When another surface already showed it (the gowl bar's
    ;; toast), splitting the selected window as well only rearranges
    ;; the user's editor -- the split is still there when they come
    ;; back to that frame, with no idea why.
    (when (and (not quiet)
               (memq urg cmacs-notify-daemon-pop-to-buffer-urgencies)
               (not (cmacs-notify-daemon--displayed-elsewhere-p n)))
      (display-buffer (cmacs-notify-daemon-refresh)))))

(defun cmacs-notify-daemon--displayed-elsewhere-p (n)
  "Return non-nil when another surface already showed notification N.
Asks `cmacs-notify-daemon-displayed-elsewhere-functions'.  An error in
one of them counts as \"not shown\": falling back to the buffer is
safe, falling back to silence for a critical notification is not."
  (condition-case err
      (run-hook-with-args-until-success
       'cmacs-notify-daemon-displayed-elsewhere-functions n)
    (error
     (message "cmacs-notify-daemon: displayed-elsewhere check failed: %s"
              (error-message-string err))
     nil)))

;;; The specification's methods

(defun cmacs-notify-daemon--notify (app-name replaces-id app-icon
                                             summary body actions
                                             hints expire-timeout)
  "Handle org.freedesktop.Notifications.Notify.
Returns the notification id, which the sender uses to replace or close
it later."
  (let* ((urgency (cmacs-notify-daemon--urgency hints))
         (id (if (and (integerp replaces-id) (> replaces-id 0))
                 replaces-id
               ;; A sender may name any id in replaces_id, the next one
               ;; included: pass over those in use, or two notifications
               ;; share one.
               (while (or (not (eq 'free (gethash
                                          cmacs-notify-daemon--next-id
                                          cmacs-notify-daemon--active 'free)))
                          (cmacs-notify-daemon--find
                           cmacs-notify-daemon--next-id))
                 (setq cmacs-notify-daemon--next-id
                       (if (>= cmacs-notify-daemon--next-id 4294967295)
                           1
                         (1+ cmacs-notify-daemon--next-id))))
               (prog1 cmacs-notify-daemon--next-id
                 ;; Stay inside uint32 and never hand out 0, which the
                 ;; specification reserves.
                 (setq cmacs-notify-daemon--next-id
                       (if (>= cmacs-notify-daemon--next-id 4294967295)
                           1
                         (1+ cmacs-notify-daemon--next-id))))))
         (timeout (cond ((and (integerp expire-timeout) (> expire-timeout 0))
                         expire-timeout)
                        ;; 0 means "never expire"; -1 means "your choice".
                        ((eql expire-timeout 0) nil)
                        (t cmacs-notify-daemon-default-timeout)))
         (n (list :id id
                  :app (or app-name "")
                  :icon (or app-icon "")
                  :summary (or summary "")
                  :body (or body "")
                  :urgency urgency
                  :actions (cmacs-notify-daemon--parse-actions actions)
                  :category (cmacs-notify-daemon--hint hints "category")
                  :hints hints
                  :timeout timeout
                  :time (current-time))))
    ;; A replacing notification supersedes the old entry rather than
    ;; stacking a second one -- that is what replaces_id is for, and a
    ;; progress notification would otherwise fill history by itself.
    (when (and (integerp replaces-id) (> replaces-id 0))
      (let ((old (gethash id cmacs-notify-daemon--active)))
        (when (timerp old) (cancel-timer old)))
      (setq cmacs-notify-daemon-history
            (cl-remove id cmacs-notify-daemon-history
                       :key (lambda (e) (plist-get e :id)))))
    (puthash id
             (when timeout
               (run-with-timer (/ timeout 1000.0) nil
                               (lambda ()
                                 ;; Reason 1: expired.
                                 (cmacs-notify-daemon--close id 1)
                                 (when (get-buffer
                                        cmacs-notify-daemon-buffer)
                                   (cmacs-notify-daemon-refresh)))))
             cmacs-notify-daemon--active)
    (cmacs-notify-daemon--deliver n)
    id))

(defun cmacs-notify-daemon--close-notification (id)
  "Handle org.freedesktop.Notifications.CloseNotification for ID."
  ;; Reason 3: closed by a CloseNotification call.
  (cmacs-notify-daemon--close id 3)
  (when (get-buffer cmacs-notify-daemon-buffer)
    (cmacs-notify-daemon-refresh))
  ;; The specification's return is empty; dbus.el wants something.
  :ignore)

(defun cmacs-notify-daemon--capabilities ()
  "Handle org.freedesktop.Notifications.GetCapabilities.

Deliberately conservative.  A capability here is a promise: claiming
\"body-markup\" and then showing the markup as literal text is worse
for the sender than not claiming it, because it cannot tell."
  (list (list "body"          ; a multi-line body is rendered
              "body-hyperlinks" ; Org linkifies URLs in the body
              "actions"       ; ActionInvoked is emitted, from the buffer
              "persistence"   ; history outlives the notification
              "icon-static")))

(defun cmacs-notify-daemon--server-information ()
  "Handle org.freedesktop.Notifications.GetServerInformation."
  (list "cmacs" "Zach Podbielniak"
        (or (and (boundp 'emacs-version) emacs-version) "unknown")
        cmacs-notify-daemon-spec-version))

;;; Registration

(defun cmacs-notify-daemon--owner ()
  "Return the current owner of the notification name, or nil."
  (ignore-errors
    (dbus-get-name-owner :session cmacs-notify-daemon-service)))

(defun cmacs-notify-daemon--register-methods ()
  "Register the four specification methods, recording them for release."
  (setq cmacs-notify-daemon--objects
        (list
         (dbus-register-method
          :session cmacs-notify-daemon-service cmacs-notify-daemon-path
          cmacs-notify-daemon-interface "Notify"
          #'cmacs-notify-daemon--notify t)
         (dbus-register-method
          :session cmacs-notify-daemon-service cmacs-notify-daemon-path
          cmacs-notify-daemon-interface "CloseNotification"
          #'cmacs-notify-daemon--close-notification t)
         (dbus-register-method
          :session cmacs-notify-daemon-service cmacs-notify-daemon-path
          cmacs-notify-daemon-interface "GetCapabilities"
          #'cmacs-notify-daemon--capabilities t)
         (dbus-register-method
          :session cmacs-notify-daemon-service cmacs-notify-daemon-path
          cmacs-notify-daemon-interface "GetServerInformation"
          #'cmacs-notify-daemon--server-information t))))

;;;###autoload
(define-minor-mode cmacs-notify-daemon-mode-global
  "Own org.freedesktop.Notifications and deliver notifications in Emacs.

Enabling claims the name only if it is free.  Under GNOME, GNOME Shell
already owns it and this is a no-op that says so -- taking the name
from a running shell would break its own notifications and gain
nothing, since GNOME's are already visible.

Disabling releases the name, so a daemon started afterwards gets it."
  :global t
  :group 'cmacs-notify-daemon
  :lighter " Notify"
  (if cmacs-notify-daemon-mode-global
      (let ((owner (cmacs-notify-daemon--owner)))
        (cond
         (cmacs-notify-daemon--registered
          nil)                          ; already ours
         (owner
          (setq cmacs-notify-daemon-mode-global nil)
          (message
           "cmacs-notify-daemon: %s is already owned by %s; not claiming it"
           cmacs-notify-daemon-service owner))
         (t
          (condition-case err
              (let ((result (dbus-register-service
                             :session cmacs-notify-daemon-service
                             :do-not-queue)))
                ;; :do-not-queue means we either get it outright or we
                ;; do not; queueing would leave us silently inactive
                ;; and then silently active later when the other daemon
                ;; exited, which is worse than failing now.
                (if (memq result '(:primary-owner :already-owner))
                    (progn
                      (cmacs-notify-daemon--register-methods)
                      (setq cmacs-notify-daemon--registered t)
                      (message "cmacs-notify-daemon: serving %s"
                               cmacs-notify-daemon-service))
                  (setq cmacs-notify-daemon-mode-global nil)
                  (message "cmacs-notify-daemon: could not claim %s (%s)"
                           cmacs-notify-daemon-service result)))
            (error
             (setq cmacs-notify-daemon-mode-global nil)
             (message "cmacs-notify-daemon: %s"
                      (error-message-string err)))))))
    (when cmacs-notify-daemon--registered
      (dolist (obj cmacs-notify-daemon--objects)
        (ignore-errors (dbus-unregister-object obj)))
      (setq cmacs-notify-daemon--objects nil)
      (ignore-errors
        (dbus-unregister-service :session cmacs-notify-daemon-service))
      (setq cmacs-notify-daemon--registered nil))))

;;;###autoload
(defun cmacs-notify-daemon-serving-p ()
  "Return non-nil when this Emacs is the notification daemon."
  cmacs-notify-daemon--registered)

(provide 'cmacs-notify-daemon)

;;; cmacs-notify-daemon.el ends here
