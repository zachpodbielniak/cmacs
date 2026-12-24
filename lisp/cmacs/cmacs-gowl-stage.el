;;; cmacs-gowl-stage.el --- Staged windows: on no screen, presented when ready  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; A staged window runs in this `--gowl' session -- its clipboard, its
;; fonts, its portals, its GPU -- but on no screen.  gowl gives it a
;; headless output of its own that is never in the output layout
;; (deps/gowl/src/core/gowl-stage.c, deps/gowl/docs/stage.org), so it
;; keeps drawing, can be captured and clicked without the person's
;; pointer or focus moving, and is presented onto a monitor when it is
;; ready.
;;
;; The loop this file serves:
;;
;;   1. An agent opens a program staged (`stage_spawn', or
;;      `cmacs-gowl-stage-spawn'), or a person hands it a window
;;      (`cmacs-gowl-stage-window').
;;   2. The agent drives it with the stage tools
;;      (cmacs-gowl-stage-tools.el) and says when it is done
;;      (`stage_ready').  Nothing moves.
;;   3. That raises a toast and lights a bar slot; the person presents it
;;      (`cmacs-gowl-stage-present'), peeks at it
;;      (`cmacs-gowl-stage-peek'), or closes it -- from the slot, or from
;;      `M-x cmacs-gowl-staged'.
;;
;; Ownership.  Every staged window has an OWNER: "user" for one a person
;; staged, the brigade task's id for one an agent opened, or "mcp" for an
;; MCP client that is no brigade task.  An agent sees and drives only its
;; own (cmacs-gowl-stage-tools.el enforces that); a person sees all of
;; them, and `cmacs-gowl-stage-give' hands one over.
;;
;; Threading.  The compositor's "stage-changed" signal reaches Lisp
;; through `cmacs-gowl-stage-changed-functions', which run on Emacs's
;; thread.  The handler here only records state and arms a timer; the
;; toast and the slot are pushed from that timer, never from the signal.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-gowl-switcher)
(require 'tabulated-list)

(declare-function gowl-running-p "cmacs-gowl.c")
(declare-function gowl-stage-available-p "cmacs-gowl.c")
(declare-function gowl-stage-spawn "cmacs-gowl.c")
(declare-function gowl-stage-pid "cmacs-gowl.c")
(declare-function gowl-stage-forget-pid "cmacs-gowl.c")
(declare-function gowl-stage-client "cmacs-gowl.c")
(declare-function gowl-present-client "cmacs-gowl.c")
(declare-function gowl-staged-clients "cmacs-gowl.c")
(declare-function gowl-client-staged-p "cmacs-gowl.c")
(declare-function gowl-stage-info "cmacs-gowl.c")
(declare-function gowl-stage-ready "cmacs-gowl.c")
(declare-function gowl-client-info "cmacs-gowl.c")
(declare-function gowl-client-pid "cmacs-gowl.c")
(declare-function gowl-close-client "cmacs-gowl.c")
(declare-function gowl-focused-client "cmacs-gowl.c")
(declare-function gowl-screenshot-client "cmacs-gowl.c")
(declare-function gowl-screenshot-save-png "cmacs-gowl.c")
(declare-function gowl-bar-notify "cmacs-gowl.c")
(declare-function cmacs-gowl-bar-slot-set "cmacs-gowl-bar-slots")
(declare-function cmacs-gowl-bar-slot-remove "cmacs-gowl-bar-slots")

(defvar cmacs-gowl-stage-changed-functions)

(defgroup cmacs-gowl-stage nil
  "Windows that run on no screen until they are presented."
  :group 'cmacs
  :prefix "cmacs-gowl-stage-")

(defcustom cmacs-gowl-stage-default-size '(1280 . 800)
  "The stage size (WIDTH . HEIGHT) a window gets when none is named."
  :type '(cons (integer :tag "Width") (integer :tag "Height")))

(defcustom cmacs-gowl-stage-notify t
  "Non-nil to raise a bar toast when a staged window is marked ready."
  :type 'boolean)

(defcustom cmacs-gowl-stage-bar-slot t
  "Non-nil to show a bar slot while staged windows are waiting.
Clicking it presents the newest ready one (left button) or opens
`cmacs-gowl-staged' (any other button)."
  :type 'boolean)

(defcustom cmacs-gowl-stage-peek-interval 0.5
  "Seconds between pictures in a `cmacs-gowl-stage-peek' buffer."
  :type 'number)

(defcustom cmacs-gowl-stage-shot-directory nil
  "Where stage screenshots are written; nil for $XDG_RUNTIME_DIR/cmacs/stage.
The directory is created 0700 and every picture 0600: a staged window
can show anything."
  :type '(choice (const :tag "Runtime directory" nil) directory))

;;;; Registry

(defvar cmacs-gowl-stage--owners (make-hash-table :test 'eql)
  "Client id -> owner string, for every staged window this Emacs knows.")

(defvar cmacs-gowl-stage--pending (make-hash-table :test 'eql)
  "Pid -> owner, for programs spawned staged whose window has not mapped.")

(defvar cmacs-gowl-stage--expected (make-hash-table :test 'eql)
  "Pid -> t, for programs every window of which is staged.")

(defvar cmacs-gowl-stage--ready-notes (make-hash-table :test 'eql)
  "Pid -> note, for programs whose windows are ready the moment they map.
A program moved in from an agent's desktop (`cmacs-gowl-stage-expect')
arrives finished: its windows are marked ready, with this note, as they
are staged.")

(defvar cmacs-gowl-stage--ready nil
  "Client ids marked ready and not yet presented or closed, newest first.")

(defvar cmacs-gowl-stage--refresh-timer nil
  "The timer that pushes the slot and the list buffer after an event.")

(defun cmacs-gowl-stage-available-p ()
  "Return non-nil when windows can be staged in this session."
  (and (fboundp 'gowl-running-p) (gowl-running-p)
       (fboundp 'gowl-stage-available-p) (gowl-stage-available-p)))

(defun cmacs-gowl-stage--info (client)
  "Return the alist `gowl-client-info' gives for CLIENT, or nil."
  (ignore-errors (gowl-client-info client)))

(defun cmacs-gowl-stage-client-id (client)
  "Return CLIENT's numeric id."
  (alist-get 'id (cmacs-gowl-stage--info client)))

(defun cmacs-gowl-stage--describe (client)
  "Return \"APP: TITLE\" for CLIENT."
  (let ((info (cmacs-gowl-stage--info client)))
    (format "%s: %s"
            (or (alist-get 'app-id info) "?")
            (or (alist-get 'title info) ""))))

(defun cmacs-gowl-stage--ancestors (pid)
  "Return PID and up to five ancestors of it, nearest first."
  (let ((out nil) (depth 0))
    (while (and pid (> pid 1) (< depth 6))
      (push pid out)
      (setq pid (alist-get 'ppid (ignore-errors (process-attributes pid)))
            depth (1+ depth)))
    (nreverse out)))

(defun cmacs-gowl-stage--claim-owner (client)
  "Find the owner a pending spawn recorded for CLIENT's process tree."
  (let ((pid (ignore-errors (gowl-client-pid client))))
    (cl-loop for p in (and (integerp pid) (cmacs-gowl-stage--ancestors pid))
             for owner = (gethash p cmacs-gowl-stage--pending)
             when owner
             return (progn
                      ;; A program staged by `cmacs-gowl-stage-expect'
                      ;; keeps its owner for the windows still to come.
                      (unless (gethash p cmacs-gowl-stage--expected)
                        (remhash p cmacs-gowl-stage--pending))
                      owner))))

(defun cmacs-gowl-stage--claim-note (client)
  "Return the ready note recorded for CLIENT's process tree, or nil.
Not removed: every window of the program is ready, not only the first."
  (let ((pid (ignore-errors (gowl-client-pid client))))
    (cl-loop for p in (and (integerp pid) (cmacs-gowl-stage--ancestors pid))
             for note = (gethash p cmacs-gowl-stage--ready-notes)
             when note return note)))

(defun cmacs-gowl-stage-owner (client)
  "Return the owner of staged CLIENT: a string, or nil when not staged."
  (when (ignore-errors (gowl-client-staged-p client))
    (or (gethash (cmacs-gowl-stage-client-id client) cmacs-gowl-stage--owners)
        "user")))

(defun cmacs-gowl-stage-windows (&optional owner)
  "Return the staged clients, oldest first; only OWNER's when given."
  (let ((all (and (cmacs-gowl-stage-available-p) (gowl-staged-clients))))
    (if owner
        (cl-remove-if-not (lambda (c) (equal (cmacs-gowl-stage-owner c) owner))
                          all)
      all)))

(defvar cmacs-brigade-current-call)     ; cmacs-brigade-tools.el

(defun cmacs-gowl-stage-caller ()
  "Return the owner string of the brigade tool call being dispatched.
The task of an in-process or relayed CLI agent, from the request plist
the dispatch binds around a handler (`cmacs-brigade-current-call'), or
\"mcp\" for a caller that is no brigade task.  Never from an argument.
The stage tools and the general `gowl_*' window tools both ask this, so
the two cannot come to disagree about whose a staged window is."
  (let ((task (plist-get (bound-and-true-p cmacs-brigade-current-call)
                         :task)))
    (if (and task (not (equal task "")))
        (format "%s" task)
      "mcp")))

(defun cmacs-gowl-stage-staged-ids ()
  "Return the ids of the staged windows, or nil when there are none.
Never signals: no compositor, or one without staging, is no window."
  (and (fboundp 'gowl-staged-clients)
       (delq nil (mapcar #'cmacs-gowl-stage-client-id
                         (ignore-errors (gowl-staged-clients))))))

(defun cmacs-gowl-stage-id-owner (id)
  "Return the owner recorded for the staged window whose id is ID.
\"user\" when none was recorded -- a window the person staged."
  (gethash id cmacs-gowl-stage--owners "user"))

(defun cmacs-gowl-stage-find (id)
  "Return the staged client whose id is ID, or nil."
  (cl-find-if (lambda (c) (eql (cmacs-gowl-stage-client-id c) id))
              (cmacs-gowl-stage-windows)))

;;;; Staging

;;;###autoload
(defun cmacs-gowl-stage-spawn (command &rest plist)
  "Run COMMAND with its first window staged; return the pid.
PLIST keys: :width and :height size the stage (default
`cmacs-gowl-stage-default-size'), :owner names who it belongs to
\(default \"user\"), and :every, when non-nil, stages EVERY window the
program maps rather than only the first (`gowl-stage-pid' EVERY), until
one of them is presented -- what an agent's spawn uses, so a second
window the program opens (Ctrl+N in a browser) cannot land on the
person's screen."
  (interactive (list (read-shell-command "Run staged: ")))
  (unless (cmacs-gowl-stage-available-p)
    (user-error "Staging needs a running gowl that supports it"))
  (let* ((w (or (plist-get plist :width) (car cmacs-gowl-stage-default-size)))
         (h (or (plist-get plist :height) (cdr cmacs-gowl-stage-default-size)))
         (pid (gowl-stage-spawn command w h)))
    (when (plist-get plist :every)
      ;; The first window is already registered by `gowl-stage-spawn'
      ;; (under the lock, so it cannot map first); this adds the rest.
      (gowl-stage-pid pid w h t)
      (puthash pid t cmacs-gowl-stage--expected))
    (puthash pid (or (plist-get plist :owner) "user") cmacs-gowl-stage--pending)
    (when (called-interactively-p 'interactive)
      (message "Started %s staged (pid %d)" command pid))
    pid))

(defun cmacs-gowl-stage-expect (pid owner &rest plist)
  "Stage every window PID is about to map, for OWNER.
For a program arriving from elsewhere -- gowl-hop moving it in from an
agent's desktop -- rather than started here.  PLIST keys: :width and
:height size the stage; :note, when given, marks each window ready with
it as it arrives, which raises the toast.  Undo with
`cmacs-gowl-stage-forget'."
  (unless (cmacs-gowl-stage-available-p)
    (error "Staging needs a running gowl that supports it"))
  (gowl-stage-pid pid (plist-get plist :width) (plist-get plist :height) t)
  (puthash pid owner cmacs-gowl-stage--pending)
  (puthash pid t cmacs-gowl-stage--expected)
  (if (plist-get plist :note)
      (puthash pid (plist-get plist :note) cmacs-gowl-stage--ready-notes)
    (remhash pid cmacs-gowl-stage--ready-notes))
  pid)

(defun cmacs-gowl-stage-forget (pid)
  "Take back `cmacs-gowl-stage-expect' for PID, as when the move failed."
  (remhash pid cmacs-gowl-stage--pending)
  (remhash pid cmacs-gowl-stage--expected)
  (remhash pid cmacs-gowl-stage--ready-notes)
  (when (cmacs-gowl-stage-available-p)
    (ignore-errors (gowl-stage-forget-pid pid))))

;;;###autoload
(defun cmacs-gowl-stage-window (&optional client owner)
  "Take CLIENT (default the focused window) off the screen onto a stage.
OWNER (default \"user\") is who may drive it; with a prefix argument
the window is handed to \"mcp\", the external MCP client."
  (interactive (list nil (and current-prefix-arg "mcp")))
  (let ((client (or client (gowl-focused-client)
                    (user-error "No window is focused"))))
    (gowl-stage-client client)
    (puthash (cmacs-gowl-stage-client-id client) (or owner "user")
             cmacs-gowl-stage--owners)
    (cmacs-gowl-stage--schedule-refresh)
    client))

(defun cmacs-gowl-stage-give (client owner)
  "Make OWNER the owner of staged CLIENT: who may drive it from now on."
  (interactive
   (let ((c (cmacs-gowl-stage--read-client "Give which window: ")))
     (list c (read-string "Owner (a brigade task id, \"mcp\" or \"user\"): "
                          nil nil "mcp"))))
  (unless (gowl-client-staged-p client)
    (user-error "That window is not staged"))
  (puthash (cmacs-gowl-stage-client-id client) owner cmacs-gowl-stage--owners)
  (cmacs-gowl-stage--schedule-refresh))

;;;; Presenting

(defun cmacs-gowl-stage--read-client (prompt &optional ready-first)
  "Read a staged client with PROMPT; READY-FIRST puts ready ones first."
  (let* ((clients (cmacs-gowl-stage-windows))
         (clients (if ready-first
                      (cl-sort (copy-sequence clients) #'>
                               :key (lambda (c)
                                      (if (memq (cmacs-gowl-stage-client-id c)
                                                cmacs-gowl-stage--ready)
                                          1 0)))
                    clients))
         (table (cmacs-gowl-switcher-unique-labels
                 (mapcar (lambda (c)
                           (cons (format "%s  [%s]%s"
                                         (cmacs-gowl-stage--describe c)
                                         (cmacs-gowl-stage-owner c)
                                         (if (plist-get (gowl-stage-info c) :ready)
                                             "  ready" ""))
                                 c))
                         clients))))
    (unless table
      (user-error "Nothing is staged"))
    (cdr (assoc (completing-read prompt table nil t nil nil (caar table))
                table))))

;;;###autoload
(defun cmacs-gowl-stage-present (&optional client)
  "Put staged CLIENT on the focused monitor and focus it.
Interactively, the newest ready window, or one read with completion."
  (interactive
   (list (or (and (not current-prefix-arg)
                  (car cmacs-gowl-stage--ready)
                  (cmacs-gowl-stage-find (car cmacs-gowl-stage--ready)))
             (cmacs-gowl-stage--read-client "Present: " t))))
  (when (and client (gowl-present-client client))
    (cmacs-gowl-stage--schedule-refresh)
    t))

;;;###autoload
(defun cmacs-gowl-stage-discard (client)
  "Ask staged CLIENT to close, as its close button would."
  (interactive (list (cmacs-gowl-stage--read-client "Close staged: ")))
  (gowl-close-client client))

;;;; Pictures

(defun cmacs-gowl-stage--shot-dir ()
  "Return the private directory stage pictures go in, made if need be."
  (let ((dir (or cmacs-gowl-stage-shot-directory
                 (expand-file-name "cmacs/stage"
                                   (or (getenv "XDG_RUNTIME_DIR")
                                       temporary-file-directory)))))
    (with-file-modes #o700 (make-directory dir t))
    dir))

(defun cmacs-gowl-stage-screenshot (client &optional file)
  "Save a picture of staged CLIENT as a PNG and return (FILE W H).
FILE defaults to stage-ID.png in `cmacs-gowl-stage-shot-directory'."
  (let* ((shot (or (gowl-screenshot-client client)
                   (error "Could not capture the staged window")))
         (file (or file (expand-file-name
                         (format "stage-%s.png" (cmacs-gowl-stage-client-id client))
                         (cmacs-gowl-stage--shot-dir)))))
    (with-file-modes #o600
      (gowl-screenshot-save-png (nth 0 shot) (nth 1 shot) (nth 2 shot) file))
    (list file (nth 0 shot) (nth 1 shot))))

;;;; Peek: a live picture in a buffer

(defvar-local cmacs-gowl-stage--peek-client nil)
(defvar-local cmacs-gowl-stage--peek-timer nil
  "The repeating timer redrawing this peek buffer.")
;; Survives a major-mode switch: `cmacs-gowl-stage-peek' on a buffer
;; that is already peeking re-enters the mode, whose
;; `kill-all-local-variables' used to drop the only reference to the
;; running timer -- it then ticked (a screenshot under the gowl lock
;; every half second) for the rest of the session.
(put 'cmacs-gowl-stage--peek-timer 'permanent-local t)

(defvar cmacs-gowl-stage-peek-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'cmacs-gowl-stage-peek-present)
    (define-key map (kbd "k") #'cmacs-gowl-stage-peek-discard)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap of `cmacs-gowl-stage-peek-mode'.")

(define-derived-mode cmacs-gowl-stage-peek-mode special-mode "Stage-Peek"
  "A live picture of a staged window.
\\<cmacs-gowl-stage-peek-mode-map>
\\[cmacs-gowl-stage-peek-present]	present it
\\[cmacs-gowl-stage-peek-discard]	close it
\\[quit-window]	stop looking"
  (setq-local cursor-type nil)
  (add-hook 'kill-buffer-hook #'cmacs-gowl-stage--peek-stop nil t))

(defun cmacs-gowl-stage--peek-stop ()
  "Stop this peek buffer's timer."
  (when (timerp cmacs-gowl-stage--peek-timer)
    (cancel-timer cmacs-gowl-stage--peek-timer))
  (setq cmacs-gowl-stage--peek-timer nil))

(defun cmacs-gowl-stage--peek-tick (buffer)
  "Redraw the peek BUFFER while it is on screen and its window staged."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((client cmacs-gowl-stage--peek-client))
        (cond
         ((not (ignore-errors (gowl-client-staged-p client)))
          (cmacs-gowl-stage--peek-stop)
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert "The window is no longer staged.\n")))
         ((get-buffer-window buffer 'visible)
          (let* ((shot (ignore-errors (cmacs-gowl-stage-screenshot client)))
                 (inhibit-read-only t))
            (when shot
              (erase-buffer)
              (insert (cmacs-gowl-stage--describe client) "\n\n")
              (insert-image (create-image (car shot) 'png nil
                                          :max-width (window-pixel-width
                                                      (get-buffer-window buffer))))
              (clear-image-cache (car shot))))))))))

;;;###autoload
(defun cmacs-gowl-stage-peek (client)
  "Show a live picture of staged CLIENT without presenting it."
  (interactive (list (cmacs-gowl-stage--read-client "Peek at: " t)))
  (let ((buffer (get-buffer-create
                 (format "*stage: %s*" (cmacs-gowl-stage--describe client)))))
    (with-current-buffer buffer
      ;; Stop a timer from an earlier peek BEFORE the mode switch, which
      ;; resets buffer-local state.
      (cmacs-gowl-stage--peek-stop)
      (cmacs-gowl-stage-peek-mode)
      (setq cmacs-gowl-stage--peek-client client)
      (setq cmacs-gowl-stage--peek-timer
            (run-at-time 0 cmacs-gowl-stage-peek-interval
                         #'cmacs-gowl-stage--peek-tick buffer)))
    (pop-to-buffer buffer)))

(defun cmacs-gowl-stage-peek-present ()
  "Present the window this peek buffer shows."
  (interactive)
  (let ((client cmacs-gowl-stage--peek-client))
    (quit-window t)
    (cmacs-gowl-stage-present client)))

(defun cmacs-gowl-stage-peek-discard ()
  "Close the window this peek buffer shows."
  (interactive)
  (let ((client cmacs-gowl-stage--peek-client))
    (quit-window t)
    (cmacs-gowl-stage-discard client)))

;;;; The list buffer

(defvar cmacs-gowl-staged-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'cmacs-gowl-staged-present)
    (define-key map (kbd "v") #'cmacs-gowl-staged-peek)
    (define-key map (kbd "k") #'cmacs-gowl-staged-discard)
    (define-key map (kbd "o") #'cmacs-gowl-staged-give)
    (define-key map (kbd "s") #'cmacs-gowl-stage-spawn)
    map)
  "Keymap of `cmacs-gowl-staged-mode'.")

(define-derived-mode cmacs-gowl-staged-mode tabulated-list-mode "Staged"
  "The windows running on no screen.
\\<cmacs-gowl-staged-mode-map>
\\[cmacs-gowl-staged-present]	present the window on this line
\\[cmacs-gowl-staged-peek]	peek at it without presenting it
\\[cmacs-gowl-staged-discard]	close it
\\[cmacs-gowl-staged-give]	give it to another owner
\\[cmacs-gowl-stage-spawn]	start a program staged"
  (setq tabulated-list-format [("Id" 5 t) ("Program" 18 t) ("Title" 30 t)
                               ("Owner" 14 t) ("Size" 10 nil) ("Ready" 6 t)
                               ("Note" 0 nil)])
  (setq tabulated-list-sort-key nil)
  (add-hook 'tabulated-list-revert-hook #'cmacs-gowl-staged--entries nil t)
  (tabulated-list-init-header))

(defun cmacs-gowl-staged--entries ()
  "Fill `tabulated-list-entries' from the compositor."
  (setq tabulated-list-entries
        (mapcar
         (lambda (c)
           (let ((info (cmacs-gowl-stage--info c))
                 (stage (gowl-stage-info c)))
             (list c
                   (vector (format "%s" (alist-get 'id info))
                           (or (alist-get 'app-id info) "")
                           (or (alist-get 'title info) "")
                           (or (cmacs-gowl-stage-owner c) "")
                           (format "%sx%s" (plist-get stage :width)
                                   (plist-get stage :height))
                           (if (plist-get stage :ready) "yes" "")
                           (or (plist-get stage :note) "")))))
         (cmacs-gowl-stage-windows))))

;;;###autoload
(defun cmacs-gowl-staged ()
  "List the staged windows."
  (interactive)
  (with-current-buffer (get-buffer-create "*Staged windows*")
    (cmacs-gowl-staged-mode)
    (cmacs-gowl-staged--entries)
    (tabulated-list-print)
    (pop-to-buffer (current-buffer))))

(defun cmacs-gowl-staged--at-point ()
  "The client on this line."
  (or (tabulated-list-get-id) (user-error "No window on this line")))

(defun cmacs-gowl-staged-present ()
  "Present the window on this line."
  (interactive)
  (cmacs-gowl-stage-present (cmacs-gowl-staged--at-point)))

(defun cmacs-gowl-staged-peek ()
  "Peek at the window on this line."
  (interactive)
  (cmacs-gowl-stage-peek (cmacs-gowl-staged--at-point)))

(defun cmacs-gowl-staged-discard ()
  "Close the window on this line."
  (interactive)
  (cmacs-gowl-stage-discard (cmacs-gowl-staged--at-point)))

(defun cmacs-gowl-staged-give (owner)
  "Give the window on this line to OWNER."
  (interactive (list (read-string "Owner: " nil nil "mcp")))
  (cmacs-gowl-stage-give (cmacs-gowl-staged--at-point) owner))

;;;; Reacting to the compositor

(defun cmacs-gowl-stage--slot-click (click)
  "A click on the stage bar slot: CLICK is the slot's click plist."
  (if (and (eq (plist-get click :button) 'left) cmacs-gowl-stage--ready)
      (cmacs-gowl-stage-present
       (cmacs-gowl-stage-find (car cmacs-gowl-stage--ready)))
    (cmacs-gowl-staged)))

(defun cmacs-gowl-stage--refresh ()
  "Push the bar slot and the list buffer from the current state."
  (setq cmacs-gowl-stage--refresh-timer nil)
  (let* ((staged (cmacs-gowl-stage-windows))
         (ids (mapcar #'cmacs-gowl-stage-client-id staged)))
    (setq cmacs-gowl-stage--ready
          (cl-remove-if-not (lambda (id) (memq id ids)) cmacs-gowl-stage--ready))
    (when (and cmacs-gowl-stage-bar-slot (fboundp 'cmacs-gowl-bar-slot-set))
      (if (null staged)
          (ignore-errors (cmacs-gowl-bar-slot-remove "stage"))
        (ignore-errors
          (cmacs-gowl-bar-slot-set
           "stage"
           :text (if cmacs-gowl-stage--ready
                     (format "%d ready" (length cmacs-gowl-stage--ready))
                   (format "%d staged" (length staged)))
           :role (if cmacs-gowl-stage--ready 'accent 'text)
           :tooltip (if cmacs-gowl-stage--ready
                        "Click to show the newest ready window; right-click for the list"
                      "Windows running on no screen; click for the list")
           :on-click #'cmacs-gowl-stage--slot-click
           :owner 'cmacs-gowl-stage))))
    (when-let* ((buffer (get-buffer "*Staged windows*")))
      (with-current-buffer buffer
        (when (derived-mode-p 'cmacs-gowl-staged-mode)
          (revert-buffer))))))

(defun cmacs-gowl-stage--schedule-refresh ()
  "Refresh soon, once, from a timer."
  (unless (timerp cmacs-gowl-stage--refresh-timer)
    (setq cmacs-gowl-stage--refresh-timer
          (run-at-time 0.05 nil #'cmacs-gowl-stage--refresh))))

(defun cmacs-gowl-stage--notify-ready (client note)
  "Raise the toast for CLIENT being ready, with NOTE."
  (when (and cmacs-gowl-stage-notify (fboundp 'gowl-bar-notify))
    (ignore-errors
      (gowl-bar-notify (format "Ready: %s" (cmacs-gowl-stage--describe client))
                       (or note "Click the stage slot on the bar to show it"))))
  (message "Staged window ready: %s%s  (M-x cmacs-gowl-stage-present)"
           (cmacs-gowl-stage--describe client)
           (if note (concat " -- " note) "")))

(defun cmacs-gowl-stage--notify-refused (client note)
  "Raise the toast for CLIENT that could not be staged, with NOTE."
  (when (and cmacs-gowl-stage-notify (fboundp 'gowl-bar-notify))
    (ignore-errors
      (gowl-bar-notify (format "Not staged: %s"
                               (cmacs-gowl-stage--describe client))
                       (or note "No stage was free; it is minimized"))))
  (message "Could not stage %s%s (it is minimized)"
           (cmacs-gowl-stage--describe client)
           (if note (concat " -- " note) "")))

(defun cmacs-gowl-stage--on-changed (client what note)
  "Handle the compositor's stage-changed signal: CLIENT, WHAT, NOTE."
  (let ((id (cmacs-gowl-stage-client-id client)))
    (pcase what
      ("staged"
       (unless (gethash id cmacs-gowl-stage--owners)
         (puthash id (or (cmacs-gowl-stage--claim-owner client) "user")
                  cmacs-gowl-stage--owners))
       (when-let* ((note (cmacs-gowl-stage--claim-note client)))
         (run-at-time 0 nil
                      (lambda ()
                        (ignore-errors (gowl-stage-ready client note))))))
      ("ready"
       (setq cmacs-gowl-stage--ready (cons id (delq id cmacs-gowl-stage--ready)))
       (run-at-time 0 nil #'cmacs-gowl-stage--notify-ready client note))
      ("refused"
       ;; It was to map staged and no stage could be had: gowl mapped
       ;; it minimized, never shown or focused.  Say so, since nothing
       ;; else will -- the person restores it if they want it.
       (run-at-time 0 nil #'cmacs-gowl-stage--notify-refused client note))
      ((or "presented" "closed")
       ;; Presenting a window presents its program: gowl has taken its
       ;; every-window entry back, so the records of it go too.
       (when (equal what "presented")
         (let ((pid (ignore-errors (gowl-client-pid client))))
           (dolist (p (and (integerp pid) (cmacs-gowl-stage--ancestors pid)))
             (when (gethash p cmacs-gowl-stage--expected)
               (remhash p cmacs-gowl-stage--expected)
               (remhash p cmacs-gowl-stage--pending)
               (remhash p cmacs-gowl-stage--ready-notes)))))
       (remhash id cmacs-gowl-stage--owners)
       (setq cmacs-gowl-stage--ready (delq id cmacs-gowl-stage--ready))))
    (cmacs-gowl-stage--schedule-refresh)))

(add-hook 'cmacs-gowl-stage-changed-functions #'cmacs-gowl-stage--on-changed)

(provide 'cmacs-gowl-stage)

;;; cmacs-gowl-stage.el ends here
