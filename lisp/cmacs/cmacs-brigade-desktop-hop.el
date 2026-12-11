;;; cmacs-brigade-desktop-hop.el --- Move a program from an agent's desktop to yours  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; An agent works in GUI programs on a desktop of its own
;; (cmacs-brigade-desktop.el): a private headless gowl nobody looks at.
;; When it has finished, the program it worked in should reach the
;; person -- the same process, with everything it has open -- without
;; the agent being able to put anything on the person's screen.
;;
;; gowl-hop (deps/gowl/tools/gowl-hop, docs/hop.org) is what makes that
;; possible: a Wayland proxy between a program and its compositor that
;; can rebuild the program's windows on another compositor, live.  So:
;;
;;   1. `desktop_launch' starts each program under its own gowl-hop
;;      (`cmacs-brigade-desktop-hop--wrap'), on the desktop's socket,
;;      offered only the protocols the person's session has too
;;      (--compat), so a later move cannot be refused for a protocol the
;;      program came to depend on.
;;
;;   2. `desktop_present' moves it into the person's session AS STAGED
;;      WINDOWS (cmacs-gowl-stage.el, deps/gowl/docs/stage.org): gowl is
;;      told beforehand that every window gowl-hop's pid maps is to be
;;      staged, owned by the agent's task and already marked ready, with
;;      the agent's note.  The person gets the ready toast and decides;
;;      the agent can keep working in the windows with the stage_*
;;      tools.  Nothing an agent calls shows a window or takes focus.
;;
;;   3. `cmacs-brigade-desktop-hand-back' (a person's command) moves a
;;      program back onto its agent's desktop.
;;
;; Every gowl-hop runs with --orphan-timeout 0: when a desktop stops,
;; the programs still on it go with it, as they did before gowl-hop;
;; the ones moved into the session are connected to the session and
;; live on.  Their control sockets are in the desktop's runtime
;; directory, which goes with the desktop, so a program that outlived
;; its desktop can no longer be handed back -- there is nothing to hand
;; it back to.
;;
;; Nothing here blocks: gowl-hop is asked over its control socket with
;; `cmacs-brigade-desktop--rpc', a network process with a callback.  The
;; move itself happens in gowl-hop's process, against the compositor's
;; dispatch thread, never on Emacs's.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-brigade-registry)
(require 'cmacs-brigade-desktop)
(require 'cmacs-gowl-stage nil t)

(declare-function gowl-running-p "cmacs-gowl.c")
(declare-function gowl-socket-name "cmacs-gowl.c")
(declare-function cmacs-gowl-stage-available-p "cmacs-gowl-stage")
(declare-function cmacs-gowl-stage-expect "cmacs-gowl-stage")
(declare-function cmacs-gowl-stage-forget "cmacs-gowl-stage")

(defgroup cmacs-brigade-desktop-hop nil
  "Moving programs from an agent's desktop to your session."
  :group 'cmacs-brigade-desktop
  :prefix "cmacs-brigade-desktop-hop-")

(defcustom cmacs-brigade-desktop-hop t
  "Whether programs launched on an agent's desktop run under gowl-hop.
Only a program started under gowl-hop can be moved to your session
\(`desktop_present').  With this nil, or with no gowl-hop to be found,
programs start as they always did and cannot be moved."
  :type 'boolean
  :group 'cmacs-brigade-desktop-hop)

(defcustom cmacs-brigade-desktop-hop-program nil
  "The gowl-hop binary, or nil to look for one.
Looked for in the source tree's deps/gowl build, then beside Emacs's
own helpers (`exec-directory', where `make install' puts it), then on
`exec-path'."
  :type '(choice (const :tag "Look for it" nil) file)
  :group 'cmacs-brigade-desktop-hop)

(defcustom cmacs-brigade-desktop-hop-migrate-timeout 8000
  "Milliseconds gowl-hop is given to rebuild a program's windows.
Past it the move fails and the program stays where it was, untouched."
  :type 'integer
  :group 'cmacs-brigade-desktop-hop)


;;;; The record

(defvar cmacs-brigade-desktop-hop--table (make-hash-table :test 'equal)
  "Desktop id -> list of programs under gowl-hop, newest first.
Each is a plist: :name (gowl-hop's instance name), :command (what the
agent asked for), :control (its control socket), :where (`desktop',
`moving' while `desktop_present' is moving it, or `session').")

(defvar cmacs-brigade-desktop-hop--counter 0
  "The last instance number given out.  Names are h1, h2, ...: short,
because the control socket's path has to fit a unix socket address.")

(defun cmacs-brigade-desktop-hop-programs (id)
  "Return the programs under gowl-hop of the desktop ID, newest first."
  (gethash id cmacs-brigade-desktop-hop--table))

(defun cmacs-brigade-desktop-hop--find (id name)
  "Return desktop ID's program NAME, or the only one when NAME is nil."
  (let ((all (cmacs-brigade-desktop-hop-programs id)))
    (if (and name (not (string-empty-p name)))
        (cl-find name all :key (lambda (p) (plist-get p :name))
                 :test #'equal)
      ;; A program being moved still counts, so the only one there is
      ;; is found and refused as moving rather than reported missing.
      (let ((here (cl-remove-if-not
                   (lambda (p) (memq (plist-get p :where) '(desktop moving)))
                   all)))
        (and (= (length here) 1) (car here))))))

(defun cmacs-brigade-desktop-hop--forget-desktop (id)
  "Drop the record of desktop ID's programs once the desktop is gone."
  (unless (cmacs-brigade-desktop--get id)
    (remhash id cmacs-brigade-desktop-hop--table)))

(add-hook 'cmacs-brigade-desktop-changed-functions
          #'cmacs-brigade-desktop-hop--forget-desktop)


;;;; Finding gowl-hop, and the session

(defun cmacs-brigade-desktop-hop-command ()
  "Return the gowl-hop binary to use, or nil when there is none."
  (or (and cmacs-brigade-desktop-hop-program
           (expand-file-name cmacs-brigade-desktop-hop-program))
      (cl-find-if #'file-executable-p
                  (append (cmacs-brigade-desktop--in-tree "gowl-hop")
                          (and (bound-and-true-p exec-directory)
                               (list (expand-file-name "gowl-hop"
                                                       exec-directory)))))
      (car (cmacs-brigade-desktop--on-path "gowl-hop"))))

(defun cmacs-brigade-desktop-hop-session-socket ()
  "Return the absolute path of your session's Wayland socket, or nil.
Nil when this Emacs is not the compositor of a running gowl session."
  (when-let* (((fboundp 'gowl-running-p))
              ((gowl-running-p))
              (name (gowl-socket-name)))
    (if (file-name-absolute-p name)
        name
      (when-let* ((runtime (getenv "XDG_RUNTIME_DIR")))
        (expand-file-name name runtime)))))

(defun cmacs-brigade-desktop-hop--control (desktop name)
  "Return the control socket gowl-hop NAME on DESKTOP listens on.
gowl-hop puts it in $XDG_RUNTIME_DIR/gowl-hop, and a program the
desktop's gowl starts inherits the desktop's runtime directory."
  (expand-file-name (concat "gowl-hop/" name ".sock")
                    (cmacs-brigade-desktop--run-dir desktop)))

(defun cmacs-brigade-desktop-hop--wrap (desktop command)
  "Return (LINE NAME CONTROL) to start COMMAND on DESKTOP under gowl-hop.
LINE is a shell command line for gowl's `spawn', which runs it with
/bin/sh -c; gowl-hop runs COMMAND with /bin/sh -c in turn, so COMMAND
means what it meant without gowl-hop.  Nil when gowl-hop is off or
there is none, and COMMAND runs as it is."
  (when-let* (((and cmacs-brigade-desktop-hop
                    (not (string-empty-p (string-trim (or command ""))))))
              (program (cmacs-brigade-desktop-hop-command))
              (wayland (cmacs-brigade-desktop--wayland desktop)))
    (let* ((name (format "h%d" (cl-incf cmacs-brigade-desktop-hop--counter)))
           (control (cmacs-brigade-desktop-hop--control desktop name))
           (session (cmacs-brigade-desktop-hop-session-socket)))
      ;; A path too long for a socket address: the program starts
      ;; without gowl-hop rather than not at all.
      (when (ignore-errors (cmacs-brigade-desktop--check-socket-path control))
        (list (mapconcat #'shell-quote-argument
                       (append (list program "run" "--display" wayland
                                     "--name" name "--orphan-timeout" "0")
                               (and session (list "--compat" session))
                               (list "--" "/bin/sh" "-c" command))
                       " ")
            name control)))))

(defvar cmacs-brigade-desktop-hop--started nil
  "(ID . NAME) of the program the launch being answered started, or nil.")

(defun cmacs-brigade-desktop-hop--record (id hop command)
  "Note that COMMAND was started on desktop ID under HOP, from the wrapper."
  (push (list :name (nth 1 hop) :control (nth 2 hop) :command command
              :where 'desktop)
        (gethash id cmacs-brigade-desktop-hop--table))
  (setq cmacs-brigade-desktop-hop--started (cons id (nth 1 hop))))

(defun cmacs-brigade-desktop-hop-newest (id)
  "Return the name the launch just answered gave its program on desktop ID.
Nil when that launch did not use gowl-hop.  Taken once: the launch's
callback calls this, and a later launch without gowl-hop answers nil."
  (prog1 (and (equal (car cmacs-brigade-desktop-hop--started) id)
              (cdr cmacs-brigade-desktop-hop--started))
    (setq cmacs-brigade-desktop-hop--started nil)))

(defun cmacs-brigade-desktop-hop--call (program method params callback
                                                &optional timeout)
  "Call METHOD with PARAMS on PROGRAM's control socket; CALLBACK (OK VALUE)."
  (cmacs-brigade-desktop--rpc
   (plist-get program :control)
   (list (append (list :jsonrpc "2.0" :id 1 :method method)
                 (and params (list :params params))))
   callback timeout))


;;;; Presenting

(defun cmacs-brigade-desktop-hop--names (id)
  "Return \"h1, h2\": the names of desktop ID's programs still on it."
  (let ((names (delq nil (mapcar (lambda (p)
                                   (and (eq (plist-get p :where) 'desktop)
                                        (plist-get p :name)))
                                 (cmacs-brigade-desktop-hop-programs id)))))
    (if names (string-join (reverse names) ", ") "none")))

(defun cmacs-brigade-desktop-present (id name note callback &optional who)
  "Move program NAME from desktop ID into your session, staged and ready.

NAME is what `desktop_launch' called it (h1, h2, ...), or nil for the
only one there is.  Its windows arrive on no screen, owned by the task
ID, marked ready with NOTE, which raises the toast; you decide when to
look.  CALLBACK gets (t SENTENCE) or (nil MESSAGE).  WHO is `agent' or
`human', as for every desktop call."
  (cmacs-brigade-desktop--do
   id "desktop_present" who callback
   (lambda (desktop)
     (let ((program (cmacs-brigade-desktop-hop--find id name))
           (session (cmacs-brigade-desktop-hop-session-socket)))
       (cond
        ((not (and (fboundp 'cmacs-gowl-stage-available-p)
                   (cmacs-gowl-stage-available-p)
                   session))
         (funcall callback nil
                  "the person's session cannot take windows from a desktop: it is not a gowl session that supports staging"))
        ((null program)
         (funcall callback nil
                  (format "%s; the programs on your desktop that can be moved are: %s.  Only a program started with desktop_launch can be."
                          (if (and name (not (string-empty-p name)))
                              (format "there is no program %s" name)
                            "say which program")
                          (cmacs-brigade-desktop-hop--names id))))
        ((eq (plist-get program :where) 'session)
         (funcall callback nil
                  (format "%s is with the person already; work in it with the stage_* tools (stage_windows lists it)"
                          (plist-get program :name))))
        ((eq (plist-get program :where) 'moving)
         ;; A second present while the first is in flight: refused, not
         ;; queued.  Two moves of one program raced to `forget' the stage
         ;; entry the other still needed.
         (funcall callback nil
                  (format "%s is being moved already; wait for that to finish"
                          (plist-get program :name))))
        (t
         ;; Claimed before the first request goes out, so a concurrent
         ;; call finds it moving.  Every path below that does not end in
         ;; the session puts it back to `desktop'.
         (setf (plist-get program :where) 'moving)
         (cmacs-brigade-desktop-hop--call
          program "hop.status" nil
          (lambda (ok status)
            (cond
             ((not ok)
              (setf (plist-get program :where) 'desktop)
              (funcall callback nil
                       (format "%s cannot be reached: %s" (plist-get program :name)
                               status)))
             ((null (alist-get 'windows status))
              (setf (plist-get program :where) 'desktop)
              (funcall callback nil
                       (format "%s has no window yet; wait for it to open one"
                               (plist-get program :name))))
             (t
              (cmacs-brigade-desktop-hop--migrate-in
               desktop program session (alist-get 'pid status) note
               callback)))))))))))

(defun cmacs-brigade-desktop-hop--same-display-p (a b)
  "Non-nil when the Wayland displays A and B name the same socket.
Both are compared as absolute paths, a bare name being under this
Emacs's runtime directory."
  (and (stringp a) (stringp b)
       (let ((runtime (or (getenv "XDG_RUNTIME_DIR") "/")))
         (equal (expand-file-name a runtime) (expand-file-name b runtime)))))

(defun cmacs-brigade-desktop-hop--settle-failed (desktop program session pid
                                                         why callback)
  "Decide what a failed move of PROGRAM (gowl-hop PID) left behind.
WHY is the failure.  A failed `hop.migrate' answer is not proof nothing
moved: the reply can be lost or time out here while gowl-hop goes on
rebuilding the windows in SESSION.  Forgetting the stage entry then
let those windows land unstaged -- on the person's screen, with the
focus.  So gowl-hop is asked again, and the entry is taken back only
when it says the program is attached and not on SESSION.  If it is on
SESSION the move worked after all; if it is still migrating, or cannot
be asked, the entry stays, so whatever lands is staged and owned."
  (let ((name (plist-get program :name)))
    (cmacs-brigade-desktop-hop--call
     program "hop.status" nil
     (lambda (ok status)
       (let ((state (and ok (alist-get 'state status)))
             (display (and ok (alist-get 'display status))))
         (cond
          ((and ok (cmacs-brigade-desktop-hop--same-display-p display session))
           (setf (plist-get program :where) 'session)
           (cmacs-brigade-desktop--changed desktop)
           (funcall callback t
                    (format "%s is now in the person's session, on no screen, and they have been told it is ready (the move answered late: %s).  To keep working in it use the stage_* tools."
                            name why)))
          ((and ok (not (equal state "migrating")))
           (cmacs-gowl-stage-forget pid)
           (setf (plist-get program :where) 'desktop)
           (funcall callback nil
                    (format "%s could not be moved, and is still on your desktop as it was: %s"
                            name why)))
          (t
           ;; Unknown: keep the stage entry.  It is safe to leave -- it
           ;; only ever stages, and goes when a window is presented.
           (setf (plist-get program :where) 'desktop)
           (funcall callback nil
                    (format "%s may still be moving (%s); if its windows arrive they are staged and yours -- check stage_windows before trying again"
                            name why)))))))))

(defun cmacs-brigade-desktop-hop--migrate-in (desktop program session pid
                                                      note callback)
  "Move PROGRAM, gowl-hop PID, from DESKTOP into SESSION, staged with NOTE."
  (let ((id (cmacs-brigade-desktop--id desktop)))
    (condition-case err
        (cmacs-gowl-stage-expect
         pid id
         :width (cmacs-brigade-desktop--layout-width desktop)
         :height (cmacs-brigade-desktop--layout-height desktop)
         :note (or note (format "From the desktop of %s" id)))
      (error (setf (plist-get program :where) 'desktop)
             (funcall callback nil (error-message-string err))
             (setq pid nil)))
    (when pid
      (cmacs-brigade-desktop-hop--call
       program "hop.migrate"
       (list :to session :timeout_ms cmacs-brigade-desktop-hop-migrate-timeout)
       (lambda (ok value)
         (if (not ok)
             (cmacs-brigade-desktop-hop--settle-failed
              desktop program session pid value callback)
           (setf (plist-get program :where) 'session)
           (cmacs-brigade-desktop--changed desktop)
           (funcall callback t
                    (format "%s is now in the person's session, on no screen, and they have been told it is ready.  They decide when to look at it.  To keep working in it use the stage_* tools (stage_windows lists its windows)."
                            (plist-get program :name)))))
       (+ 4 (/ cmacs-brigade-desktop-hop-migrate-timeout 1000))))))

;;;###autoload
(defun cmacs-brigade-desktop-hand-back (id name)
  "Move program NAME, which came from the desktop ID, back onto it.
For a program an agent showed you that it should go on working in."
  (interactive
   (let* ((ids (cl-remove-if-not
                (lambda (id)
                  (cl-find 'session (cmacs-brigade-desktop-hop-programs id)
                           :key (lambda (p) (plist-get p :where))))
                (cmacs-brigade-desktop-list)))
          (id (if ids (completing-read "Hand back to desktop: " ids nil t)
                (user-error "No program from an agent's desktop is here")))
          (names (delq nil (mapcar (lambda (p)
                                     (and (eq (plist-get p :where) 'session)
                                          (format "%s  %s" (plist-get p :name)
                                                  (plist-get p :command))))
                                   (cmacs-brigade-desktop-hop-programs id)))))
     (list id (car (split-string
                    (completing-read "Program: " names nil t))))))
  (let* ((desktop (or (cmacs-brigade-desktop--get id)
                      (user-error "There is no desktop %s" id)))
         (program (or (cmacs-brigade-desktop-hop--find id name)
                      (user-error "Desktop %s has no program %s" id name))))
    (unless (eq (plist-get program :where) 'session)
      (user-error "%s is on its desktop already" name))
    (cmacs-brigade-desktop-hop--call
     program "hop.migrate"
     (list :to (cmacs-brigade-desktop--wayland desktop)
           :timeout_ms cmacs-brigade-desktop-hop-migrate-timeout)
     (lambda (ok value)
       (if (not ok)
           (message "%s stayed here: %s" name value)
         (setf (plist-get program :where) 'desktop)
         (cmacs-brigade-desktop--changed desktop)
         (message "%s is back on the desktop of %s" name id)))
     (+ 4 (/ cmacs-brigade-desktop-hop-migrate-timeout 1000)))))


;;;; The tool

(cmacs-brigade-deftool desktop-present
    "Hand a program you worked in on your own desktop to the person: it moves, live and as it is, into their session, on no screen, and they are told it is ready.  They decide when to look at it; nothing you call shows it.  Afterwards keep working in it, if you need to, with the stage_* tools.  Only programs started with desktop_launch can be moved."
    ((program string "Which program: the name desktop_launch gave it (h1, h2, ...).  May be left out when only one is running." :optional t)
     (note string "One sentence for the person: what is ready and what to look at." :optional t))
  :group 'desktop :async t :destructive t
  (cmacs-brigade-desktop--tool
   "desktop_present" done
   (lambda (id callback)
     (cmacs-brigade-desktop-present id program note callback))))

(provide 'cmacs-brigade-desktop-hop)

;;; cmacs-brigade-desktop-hop.el ends here
