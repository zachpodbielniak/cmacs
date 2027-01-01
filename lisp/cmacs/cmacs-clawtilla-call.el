;;; cmacs-clawtilla-call.el --- Talking to an agent out loud  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; Calls, clawtilla's (docs/calls.org there): you speak, the agent hears
;; it as a message, and what it writes is read out while it is still
;; writing.  The daemon does the hearing and the speaking; this Emacs is
;; the telephone.  libclawt holds the microphone, the speaker and the
;; connection (`cmacs-clawtilla--call-open'), on threads of its own.
;;
;; One call at a time.  `cmacs-clawtilla-call' calls an agent,
;; `cmacs-clawtilla-call-answer' takes one that is calling you, and the
;; buffer *clawtilla call* shows what both of you say, with a key for the
;; microphone, the camera and the screen.
;;
;; Only a command you ran opens the microphone, the camera or the screen:
;; the C primitives refuse a hook, a timer, an agent and an RPC.  Closing
;; them is refused to nobody.  While the microphone is open the mode line
;; of every window says so.
;;
;; A call held in another client, and an agent that is calling, are said
;; above that agent's conversation, in libclawt's words.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-clawtilla-page)

(declare-function cmacs-clawtilla--call-open "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--call-state "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--call-mute "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--call-hang-up
                  "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--call-show "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--call-hide "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla-chat--banner "cmacs-clawtilla-chat")
(declare-function cmacs-clawtilla-chat-session-open "cmacs-clawtilla-chat")
(declare-function gowl-bar-notify "cmacs-gowl.c"
                  (summary &optional body panel))
(defvar cmacs-clawtilla-chat--agent)

(defcustom cmacs-clawtilla-call-microphone nil
  "What a call listens with, as GStreamer describes it, or nil.
For example \"pipewiresrc target-object=my-mic\".  Nil is the desktop's
default microphone."
  :type '(choice (const :tag "The desktop's default" nil) string)
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-call-speaker nil
  "What a call is heard on, as GStreamer describes it, or nil.
Nil is the desktop's default output."
  :type '(choice (const :tag "The desktop's default" nil) string)
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-call-echo-cancel t
  "Non-nil: take the speaker's sound out of the microphone's.
Turn it off with headphones on; the sound is then left alone."
  :type 'boolean
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-call-camera nil
  "The camera shown on a call, as GStreamer describes it, or nil.
Nil is the first camera there is."
  :type '(choice (const :tag "The first there is" nil) string)
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-call-gowl-toast t
  "Non-nil: under gowl, a bar toast when an agent calls you."
  :type 'boolean
  :group 'cmacs-clawtilla)

(defvar cmacs-clawtilla-call-indicator nil
  "What the mode line says while this Emacs is on a call.")
(put 'cmacs-clawtilla-call-indicator 'risky-local-variable t)

(defvar cmacs-clawtilla-call--others nil
  "Calls and rings by connection: an alist of connection to plist.
The plist has `:calls' and `:rings', each a list of (DATA . TEXT).")

(defvar cmacs-clawtilla-call--said nil
  "What was said on the call, newest first: (WHO . TEXT).")
(defvar cmacs-clawtilla-call--saying nil
  "What somebody is still saying: (WHO . TEXT), or nil.")
(defvar cmacs-clawtilla-call--activity nil
  "What the agent on the call is doing, as the daemon names it.")
(defvar cmacs-clawtilla-call--trouble nil
  "What is wrong with the call while it goes on, or nil.")

(defconst cmacs-clawtilla-call--buffer "*clawtilla call*")

(defun cmacs-clawtilla-call-state ()
  "Return the call this Emacs holds as an alist, or nil."
  (when-let* (((fboundp 'cmacs-clawtilla--call-state))
              (json (cmacs-clawtilla--call-state)))
    (cmacs-clawtilla--parse json)))

(defun cmacs-clawtilla-call--supported ()
  "Signal unless this build can hold a call."
  (unless (fboundp 'cmacs-clawtilla--call-open)
    (user-error "This cmacs was built without calls")))


;;;; What is said about it.

(defun cmacs-clawtilla-call--yes (key state)
  "Return non-nil when KEY is true in STATE."
  (eq t (alist-get key state)))

(defun cmacs-clawtilla-call--status (state)
  "Return the line about the call STATE, this Emacs's own."
  (let ((agent (or (alist-get 'agent state) "an agent")))
    (concat
     (if (not (cmacs-clawtilla-call--yes 'connected state))
         (format "Calling %s…" agent)
       (format "On a call with %s: %s" agent
               (cond ((cmacs-clawtilla-call--yes 'muted state)
                      "your microphone is muted")
                     (t (or cmacs-clawtilla-call--activity "listening")))))
     (if (cmacs-clawtilla-call--yes 'camera state) "  it sees your camera" "")
     (if (cmacs-clawtilla-call--yes 'screen state) "  it sees your screen" "")
     (if cmacs-clawtilla-call--trouble
         (format "  (%s)" cmacs-clawtilla-call--trouble) ""))))

(defun cmacs-clawtilla-call-banner (conn agent)
  "Return the line about a call with AGENT on CONN, or nil.
It goes above the agent's conversation: this Emacs's own call, one that
is held elsewhere, or that the agent is calling you."
  (let* ((state (cmacs-clawtilla-call-state))
         (others (alist-get conn cmacs-clawtilla-call--others))
         (own (alist-get 'call state))
         (here (lambda (entry) (equal (alist-get 'agent (car entry)) agent)))
         (ring (seq-find here (plist-get others :rings)))
         (call (seq-find (lambda (entry)
                           (and (funcall here entry)
                                (not (equal (alist-get 'call (car entry))
                                            own))))
                         (plist-get others :calls)))
         (line
          (cond
           ((and state (equal agent (alist-get 'agent state))
                 (eq conn (cmacs-clawtilla--connection-by-handle
                           (alist-get 'handle state))))
            (cmacs-clawtilla-call--status state))
           (ring (cmacs-clawtilla-ask "ring-line"
                                      :ring (cons :json (cdr ring))))
           (call (cmacs-clawtilla-ask "call-line"
                                      :call (cons :json (cdr call)))))))
    (when (and line (not (string-empty-p line)))
      ;; The line goes into a header line, where % means something.
      (concat (propertize
               (format " ☎ %s " (string-replace
                                 "%" "%%" (cmacs-clawtilla-call--plain line)))
               'face 'cmacs-clawtilla-badge)
              " "))))

(defun cmacs-clawtilla-call--plain (text)
  "Return TEXT, which an agent may have written, as one line of text."
  (string-trim (replace-regexp-in-string "[[:cntrl:][:space:]]+" " "
                                         (substring-no-properties
                                          (or text "")))))

(defun cmacs-clawtilla-call--indicate (state)
  "Say in the mode line that STATE, a call, is on; nil takes it away."
  (setq cmacs-clawtilla-call-indicator
        (and state
             (propertize (if (cmacs-clawtilla-call--yes 'muted state)
                             " ☎muted" " ☎MIC")
                         'face (if (cmacs-clawtilla-call--yes 'muted state)
                                   'cmacs-clawtilla-dim
                                 '(:foreground "red" :weight bold))
                         'help-echo
                         (format "On a call with %s: \
M-x cmacs-clawtilla-call-hang-up"
                                 (or (alist-get 'agent state) "an agent")))))
  (let ((string (if (listp global-mode-string) global-mode-string
                  (list global-mode-string))))
    (setq global-mode-string
          (if state
              (if (memq 'cmacs-clawtilla-call-indicator string) string
                (append (or string '("")) '(cmacs-clawtilla-call-indicator)))
            (delq 'cmacs-clawtilla-call-indicator string))))
  (force-mode-line-update t))

(defun cmacs-clawtilla-call--redraw ()
  "Say everywhere how the call stands."
  (let ((state (cmacs-clawtilla-call-state)))
    (cmacs-clawtilla-call--indicate state)
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (derived-mode-p 'cmacs-clawtilla-chat-mode)
          (cmacs-clawtilla-chat--banner cmacs-clawtilla-connection))))
    (when-let* ((buffer (get-buffer cmacs-clawtilla-call--buffer)))
      (with-current-buffer buffer
        (when (derived-mode-p 'cmacs-clawtilla-call-mode)
          (cmacs-clawtilla-call--draw state))))))

(defun cmacs-clawtilla-call--draw (state)
  "Draw the call STATE in the current buffer."
  (let ((inhibit-read-only t)
        (end (= (point) (point-max))))
    (erase-buffer)
    (insert (propertize (if state
                            (cmacs-clawtilla-call--plain
                             (cmacs-clawtilla-call--status state))
                          "The call is over")
                        'face 'cmacs-clawtilla-heading)
            "\n")
    (when-let* ((leaves (alist-get 'leaves state)))
      (unless (equal leaves "")
        (insert (cmacs-clawtilla-dim
                 (format "The sound of this call is sent to %s."
                         (cmacs-clawtilla-call--plain leaves)))
                "\n")))
    (when state
      (insert (cmacs-clawtilla-dim
               "m microphone   c camera   s screen   H hang up")
              "\n"))
    (insert "\n")
    (dolist (line (reverse (if cmacs-clawtilla-call--saying
                               (cons cmacs-clawtilla-call--saying
                                     cmacs-clawtilla-call--said)
                             cmacs-clawtilla-call--said)))
      (insert (propertize (if (equal (car line) "caller") "You"
                            (or (alist-get 'agent state) "Agent"))
                          'face 'cmacs-clawtilla-agent)
              "  "
              (if (eq line cmacs-clawtilla-call--saying)
                  (cmacs-clawtilla-dim
                   (cmacs-clawtilla-call--plain (cdr line)))
                (cmacs-clawtilla-call--plain (cdr line)))
              "\n"))
    (when end
      (goto-char (point-max))
      (dolist (window (get-buffer-window-list nil nil t))
        (set-window-point window (point-max))))))


;;;; Calling.

(defun cmacs-clawtilla-call--begin (conn agent ring)
  "Call AGENT on CONN or, with RING, take the call that it is."
  (cmacs-clawtilla-call--supported)
  (when (cmacs-clawtilla-call-state)
    (user-error "You are on a call already; \
M-x cmacs-clawtilla-call-hang-up ends it"))
  (setq cmacs-clawtilla-call--said nil
        cmacs-clawtilla-call--saying nil
        cmacs-clawtilla-call--activity nil
        cmacs-clawtilla-call--trouble nil)
  (cmacs-clawtilla--call-open
   (cmacs-clawtilla-connection-handle conn) agent ring
   cmacs-clawtilla-call-microphone cmacs-clawtilla-call-speaker
   cmacs-clawtilla-call-echo-cancel
   (lambda (_json err)
     (cmacs-clawtilla-call--redraw)
     (when err (message "clawtilla: %s" err))))
  (with-current-buffer (get-buffer-create cmacs-clawtilla-call--buffer)
    (unless (derived-mode-p 'cmacs-clawtilla-call-mode)
      (cmacs-clawtilla-call-mode))
    (setq-local cmacs-clawtilla-connection conn)
    (cmacs-clawtilla-display (current-buffer)))
  (cmacs-clawtilla-call--redraw))

;;;###autoload
(defun cmacs-clawtilla-call (agent &optional conn)
  "Call AGENT on CONN and talk to it.
In a conversation that is its agent.  Speak when you like: it goes to
the agent once you have been silent for a moment, and it stops talking
when you talk over it.  Nothing said approves anything."
  (interactive
   (let ((conn (cmacs-clawtilla-current)))
     (list (or (and (derived-mode-p 'cmacs-clawtilla-chat-mode)
                    cmacs-clawtilla-chat--agent)
               (cmacs-clawtilla-read-agent "Call: " conn))
           conn)))
  (when (member agent '(nil "")) (user-error "Nobody to call"))
  (cmacs-clawtilla-call--begin (or conn (cmacs-clawtilla-current)) agent nil))

(defun cmacs-clawtilla-call--ringing ()
  "Return (CONN . RING) for an agent that is calling you, or signal."
  (or (cl-loop for (conn . what) in cmacs-clawtilla-call--others
               for ring = (car (plist-get what :rings))
               when ring return (cons conn (car ring)))
      (user-error "No agent is calling you")))

;;;###autoload
(defun cmacs-clawtilla-call-answer ()
  "Take the call of the agent that is calling you."
  (interactive)
  (pcase-let ((`(,conn . ,ring) (cmacs-clawtilla-call--ringing)))
    (cmacs-clawtilla-call--begin conn (alist-get 'agent ring)
                                 (alist-get 'ring ring))))

;;;###autoload
(defun cmacs-clawtilla-call-decline ()
  "Decline the call of the agent that is calling you."
  (interactive)
  (pcase-let ((`(,conn . ,ring) (cmacs-clawtilla-call--ringing)))
    (cmacs-clawtilla-request
     conn "call.decline" (list (cons 'ring (alist-get 'ring ring)))
     (lambda (_data err)
       (message "clawtilla: %s"
                (or err (format "declined %s" (alist-get 'agent ring))))))))

(defun cmacs-clawtilla-call--elsewhere ()
  "Return (CONN . CALL) for a call held in another client, or signal.
The one of this buffer's conversation first; asks when there are more."
  (let* ((own (alist-get 'call (cmacs-clawtilla-call-state)))
         (calls (cl-loop for (conn . what) in cmacs-clawtilla-call--others
                         append (cl-loop for (call . _) in (plist-get what :calls)
                                         unless (equal own
                                                       (alist-get 'call call))
                                         collect (cons conn call))))
         (agent (and (derived-mode-p 'cmacs-clawtilla-chat-mode)
                     cmacs-clawtilla-chat--agent)))
    (cond
     ((null calls) (user-error "No agent is on a call in another client"))
     ((and agent (seq-find (lambda (entry)
                             (equal agent (alist-get 'agent (cdr entry))))
                           calls)))
     ((null (cdr calls)) (car calls))
     (t (let ((choices (mapcar (lambda (entry)
                                 (cons (alist-get 'agent (cdr entry)) entry))
                               calls)))
          (cdr (assoc (completing-read "The call with: " choices nil t)
                      choices)))))))

;;;###autoload
(defun cmacs-clawtilla-call-hang-up ()
  "End the call you are on, or one that is held in another client."
  (interactive)
  (if (and (fboundp 'cmacs-clawtilla--call-hang-up)
           (cmacs-clawtilla--call-hang-up))
      (cmacs-clawtilla-call--redraw)
    (pcase-let ((`(,conn . ,call) (cmacs-clawtilla-call--elsewhere)))
      (when (yes-or-no-p (format "End the call with %s, held elsewhere? "
                                 (alist-get 'agent call)))
        (cmacs-clawtilla-request
         conn "call.hangup" (list (cons 'call (alist-get 'call call)))
         (lambda (_data err)
           (message "clawtilla: %s" (or err "hung up"))))))))

(defun cmacs-clawtilla-call-read-along ()
  "Open the conversation of a call that is held in another client.
Every message of it is written there as it is said."
  (interactive)
  (pcase-let ((`(,conn . ,call) (cmacs-clawtilla-call--elsewhere)))
    (cmacs-clawtilla-chat-session-open
     conn (alist-get 'agent call)
     (list (cons 'sid (alist-get 'sid call))
           (cons 'room (alist-get 'room call))
           (cons 'name (alist-get 'session call))))))

(defun cmacs-clawtilla-call-mute ()
  "Mute your microphone on the call, or open it again.
Muted, nothing it hears leaves this machine.  The others are told with
`call.mute'."
  (interactive)
  (let ((state (or (cmacs-clawtilla-call-state)
                   (user-error "You are not on a call"))))
    (cmacs-clawtilla--call-mute
     (not (cmacs-clawtilla-call--yes 'muted state)))
    (cmacs-clawtilla-call--redraw)))

(defun cmacs-clawtilla-call--toggle-picture (screen)
  "Show the agent the camera, or with SCREEN a screen, or stop."
  (let ((state (or (cmacs-clawtilla-call-state)
                   (user-error "You are not on a call"))))
    (if (cmacs-clawtilla-call--yes (if screen 'screen 'camera) state)
        (cmacs-clawtilla--call-hide screen)
      (cmacs-clawtilla--call-show
       screen (and (not screen) cmacs-clawtilla-call-camera)
       (lambda (_json err)
         (cmacs-clawtilla-call--redraw)
         (when err (message "clawtilla: %s" err)))))
    (cmacs-clawtilla-call--redraw)))

(defun cmacs-clawtilla-call-camera ()
  "Show the agent on the call your camera, or stop.
It gets a still with what you say, not a film."
  (interactive)
  (cmacs-clawtilla-call--toggle-picture nil))

(defun cmacs-clawtilla-call-screen ()
  "Show the agent on the call a screen or a window, or stop.
The desktop asks which one, every time."
  (interactive)
  (cmacs-clawtilla-call--toggle-picture t))

(defun cmacs-clawtilla-call-check (&optional agent)
  "Try what hears and what speaks on a call, and say how it went.
With AGENT, a prefix argument asks for it, what its calls use.  It can
take a minute and a half: a local model has to be loaded."
  (interactive
   (list (and current-prefix-arg
              (cmacs-clawtilla-read-agent "Check the calls of: "))))
  (message "clawtilla: trying the speech services…")
  (cmacs-clawtilla-request
   (cmacs-clawtilla-current) "call.check"
   (and agent (list (cons 'agent agent)))
   (lambda (data err)
     (if err (message "clawtilla: %s" err)
       (message
        "%s"
        (string-join
         (cl-loop
          for (key . name) in '((speak . "Speaking") (hear . "Hearing")
                                (realtime . "Talking"))
          for half = (alist-get key data)
          when half collect
          (concat
           (format "%s: %s" name
                   (if (eq t (alist-get 'ok half))
                       (format "ok, %s ms" (or (alist-get 'ms half) "?"))
                     (or (alist-get 'error half) "it did not work")))
           (let ((leaves (alist-get 'leaves half)))
             (if (member leaves '(nil "")) ""
               (format "; the sound goes to %s" leaves)))
           (let ((advice (alist-get 'advice half)))
             (if (member advice '(nil "")) "" (format "\n  %s" advice)))))
         "\n"))))))


;;;; What the daemon says.

(defun cmacs-clawtilla-call--entries (data text member)
  "Return MEMBER of the reply DATA and TEXT as a list of (ROW . JSON).
The JSON is what the daemon sent, which is what the library reads."
  (let ((faithful (cmacs-clawtilla-faithful-get
                   (cmacs-clawtilla-faithful text) member)))
    (seq-map-indexed
     (lambda (row index)
       (cons row (cmacs-clawtilla-faithful-text
                  (cmacs-clawtilla-faithful-get faithful index))))
     (cmacs-clawtilla-get data member))))

(defun cmacs-clawtilla-call--refresh (conn)
  "Ask CONN which calls are on and who is calling."
  (cmacs-clawtilla-request-both
   conn "call.status" nil
   (lambda (data text err)
     ;; An older daemon has no calls, which is the same as none.
     (setf (alist-get conn cmacs-clawtilla-call--others nil t)
           (unless err
             (let ((calls (cmacs-clawtilla-call--entries data text 'calls))
                   (rings (cmacs-clawtilla-call--entries data text 'ringing)))
               (and (or calls rings) (list :calls calls :rings rings)))))
     (cmacs-clawtilla-call--redraw))))

(defun cmacs-clawtilla-call--on-ring (data)
  "Say that an agent is calling, or how its ring in DATA ended."
  (let ((agent (cmacs-clawtilla-call--plain
                (or (cmacs-clawtilla-event-detail data 'agent) "An agent")))
        (reason (cmacs-clawtilla-call--plain
                 (cmacs-clawtilla-event-detail data 'reason))))
    (when (equal (cmacs-clawtilla-event-detail data 'state) "ringing")
      (message "☎ %s is calling you%s  (%s, %s)" agent
               (if (string-empty-p reason) "" (concat ": " reason))
               (substitute-command-keys "\\[cmacs-clawtilla-call-answer]")
               (substitute-command-keys "\\[cmacs-clawtilla-call-decline]"))
      (when (and cmacs-clawtilla-call-gowl-toast (fboundp 'gowl-bar-notify))
        (ignore-errors
          (gowl-bar-notify (format "☎ %s is calling you" agent) reason))))))

(defun cmacs-clawtilla-call--on-transcript (data)
  "Take what DATA says somebody said, or is still saying."
  (let ((line (cons (cmacs-clawtilla-event-detail data 'who)
                    (or (cmacs-clawtilla-event-detail data 'text) ""))))
    (if (equal (cmacs-clawtilla-event-detail data 'final) "true")
        (progn (push line cmacs-clawtilla-call--said)
               (setq cmacs-clawtilla-call--saying nil))
      (setq cmacs-clawtilla-call--saying line))
    (when-let* ((buffer (get-buffer cmacs-clawtilla-call--buffer)))
      (with-current-buffer buffer
        (cmacs-clawtilla-call--draw (cmacs-clawtilla-call-state))))))

(defun cmacs-clawtilla-call--on-event (conn kind data)
  "Follow the calls of CONN: KIND is an event carrying DATA."
  (pcase kind
    ;; This Emacs's own telephone.
    ("client.call"
     (let ((text (alist-get 'text data)))
       (pcase (alist-get 'state data)
         ("ended"
          (message "clawtilla: the call is over%s"
                   (if (member text '(nil "")) "" (format ": %s" text))))
         ("picture-off"
          (message "clawtilla: the agent sees no picture any more%s"
                   (if (member text '(nil "")) "" (format ": %s" text))))))
     (cmacs-clawtilla-call--redraw))
    ("call.transcript"
     (when (equal (cmacs-clawtilla-event-detail data 'call)
                  (alist-get 'call (cmacs-clawtilla-call-state)))
       (cmacs-clawtilla-call--on-transcript data)))
    ("call.changed"
     (if (and (cmacs-clawtilla-event-detail data 'call)
              (equal (cmacs-clawtilla-event-detail data 'call)
                     (alist-get 'call (cmacs-clawtilla-call-state))))
         (let ((trouble (cmacs-clawtilla-event-detail data 'trouble)))
           (setq cmacs-clawtilla-call--activity
                 (cmacs-clawtilla-event-detail data 'activity)
                 cmacs-clawtilla-call--trouble
                 (and (not (member trouble '(nil ""))) trouble))
           (cmacs-clawtilla-call--redraw))
       (cmacs-clawtilla-call--refresh conn)))
    ("call.ring"
     (cmacs-clawtilla-call--on-ring data)
     (cmacs-clawtilla-call--refresh conn))))

(defun cmacs-clawtilla-call--on-state (conn state)
  "Ask what calls there are when CONN is connected; forget them otherwise.
STATE is how the connection stands."
  (if (eq state 'connected)
      (cmacs-clawtilla-call--refresh conn)
    (when (alist-get conn cmacs-clawtilla-call--others)
      (setf (alist-get conn cmacs-clawtilla-call--others nil t) nil)
      (cmacs-clawtilla-call--redraw))))

(when (fboundp 'cmacs-clawtilla--call-open)
  (add-hook 'cmacs-clawtilla-event-hook #'cmacs-clawtilla-call--on-event)
  (add-hook 'cmacs-clawtilla-state-hook #'cmacs-clawtilla-call--on-state))


;;;; The buffer.

(defvar cmacs-clawtilla-call-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "m") #'cmacs-clawtilla-call-mute)
    (define-key map (kbd "c") #'cmacs-clawtilla-call-camera)
    (define-key map (kbd "s") #'cmacs-clawtilla-call-screen)
    (define-key map (kbd "H") #'cmacs-clawtilla-call-hang-up)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `cmacs-clawtilla-call-mode'.")

(define-derived-mode cmacs-clawtilla-call-mode special-mode "Clawtilla-Call"
  "Major mode for the call this Emacs is on.
Leaving the buffer leaves the call on; `H' hangs up, and so does killing
the buffer."
  :group 'cmacs-clawtilla
  (visual-line-mode 1)
  (add-hook 'kill-buffer-hook #'cmacs-clawtilla-call--on-kill nil t))

(defun cmacs-clawtilla-call--on-kill ()
  "End the call with its buffer, so that no microphone is left open."
  (when (fboundp 'cmacs-clawtilla--call-hang-up)
    (cmacs-clawtilla--call-hang-up)
    (cmacs-clawtilla-call--indicate nil)))

(cmacs-clawtilla-setup-evil cmacs-clawtilla-call-mode-map
                            'cmacs-clawtilla-call-mode)

(provide 'cmacs-clawtilla-call)

;;; cmacs-clawtilla-call.el ends here
