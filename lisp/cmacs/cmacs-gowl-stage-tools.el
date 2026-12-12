;;; cmacs-gowl-stage-tools.el --- Agent tools for staged windows  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The tools an agent uses to work in a GUI program on no screen and hand
;; it to the person when it is done (cmacs-gowl-stage.el,
;; deps/gowl/docs/stage.org).  One `cmacs-brigade-deftool' form each, so
;; they reach in-process agents, CLI agents over the MCP relay (Claude
;; Code included) and external MCP clients alike.
;;
;; Scope.  An agent sees and drives ONLY the staged windows it owns: the
;; ones it opened with `stage_spawn', or that a person gave it
;; (`cmacs-gowl-stage-give').  The owner is decided here, from who the
;; brigade says is calling -- the task of an in-process or relayed CLI
;; agent, or "mcp" for an MCP client that is no brigade task -- never
;; from anything the model writes.  A window id an agent does not own is
;; answered exactly as one that does not exist, so one agent cannot learn
;; about another's windows by guessing ids.
;;
;; There is no "present" tool.  An agent says it is done (`stage_ready')
;; and the person decides; nothing an agent calls puts a window on the
;; person's screen or takes their focus.
;;
;; Pictures are PNG files in a 0700 directory (tool results are text, so
;; a picture reaches a model as a path), and are refused for a window the
;; redaction rules exclude (`cmacs-redact-window').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'cmacs-brigade-registry)
(require 'cmacs-gowl-stage)

(declare-function gowl-stage-pointer "cmacs-gowl.c")
(declare-function gowl-stage-resize "cmacs-gowl.c")
(declare-function gowl-stage-ready "cmacs-gowl.c")
(declare-function gowl-stage-info "cmacs-gowl.c")
(declare-function gowl-staged-clients "cmacs-gowl.c")
(declare-function gowl-client-type-text "cmacs-gowl.c")
(declare-function gowl-client-send-key "cmacs-gowl.c")
(declare-function gowl-client-pid "cmacs-gowl.c")
(declare-function gowl-close-client "cmacs-gowl.c")
(declare-function cmacs-redact-window "cmacs-redact")
(declare-function cmacs-brigade-undo--stale "cmacs-brigade-undo")

;;;; Who is calling

(defun cmacs-gowl-stage-tools--owner ()
  "Return the owner string of the stage tool call being dispatched.
`cmacs-gowl-stage-caller': read from `cmacs-brigade-current-call', the
request plist the dispatch binds around the handler -- the task of an
in-process or relayed CLI agent, or \"mcp\" for a caller that is no
brigade task.  Never from anything the model wrote.

This used to be handed over through a global set by a
`cmacs-brigade-before-tool-call-functions' hook and cleared by the
handler.  A later hook that vetoed the call left it set for whichever
stage tool ran next -- that call then acted as the vetoed caller -- and
a handler that yielded before taking it could have it overwritten.  A
dynamic binding belongs to its call and ends with it."
  (cmacs-gowl-stage-caller))

(defun cmacs-gowl-stage-tools--available ()
  "Signal a sentence when this session cannot stage windows."
  (unless (cmacs-gowl-stage-available-p)
    (error "this session cannot stage windows: it needs cmacs --gowl with a gowl that supports staging")))

(defun cmacs-gowl-stage-tools--window (owner id)
  "Return OWNER's staged window ID, or signal as if it did not exist."
  (cmacs-gowl-stage-tools--available)
  (or (and (integerp id)
           (cl-find-if (lambda (c) (eql (cmacs-gowl-stage-client-id c) id))
                       (cmacs-gowl-stage-windows owner)))
      (error "you have no staged window %s.  stage_windows lists yours; stage_spawn opens one" id)))

(defun cmacs-gowl-stage-tools--deliver (ok what)
  "Turn a delivery result OK into the sentence the model reads, about WHAT."
  (if ok (format "%s." what)
    (error "it could not be delivered: the session is locked, or a launcher or popup holds the keyboard")))

;;;; Programs that handed off

(defvar cmacs-gowl-stage-tools--spawns nil
  "Programs `stage_spawn' started that have not yet shown a staged window.
A list of plists (:pid :owner :command :time).  An entry goes when a
window of its process tree is staged, or once `stage_windows' has told
its owner that the process exited without one.")

(defconst cmacs-gowl-stage-tools--spawn-max-age 3600
  "Seconds after which an unreported spawn record is dropped unread.")

(defun cmacs-gowl-stage-tools--pid-gone-p (pid)
  "Return non-nil when process PID has exited (gone, or a zombie)."
  (let ((attrs (ignore-errors (process-attributes pid))))
    (or (null attrs) (equal (alist-get 'state attrs) "Z"))))

(defun cmacs-gowl-stage-tools--on-changed (client what _note)
  "Forget the spawn record of CLIENT's program once WHAT is \"staged\".
On `cmacs-gowl-stage-changed-functions'; O(spawns), never signals."
  (when (and (equal what "staged") cmacs-gowl-stage-tools--spawns)
    (let* ((pid (ignore-errors (gowl-client-pid client)))
           (tree (and (integerp pid) (cmacs-gowl-stage--ancestors pid))))
      (when tree
        (setq cmacs-gowl-stage-tools--spawns
              (cl-remove-if (lambda (s) (memq (plist-get s :pid) tree))
                            cmacs-gowl-stage-tools--spawns))))))

(add-hook 'cmacs-gowl-stage-changed-functions
          #'cmacs-gowl-stage-tools--on-changed)

(defun cmacs-gowl-stage-tools--take-handoffs (owner)
  "Return OWNER's spawns whose process exited without a staged window.
They are removed: each is reported once.  Old records are pruned."
  (let ((now (float-time)) (out nil) (keep nil))
    (dolist (s cmacs-gowl-stage-tools--spawns)
      (cond
       ((> (- now (plist-get s :time)) cmacs-gowl-stage-tools--spawn-max-age))
       ((and (equal (plist-get s :owner) owner)
             (cmacs-gowl-stage-tools--pid-gone-p (plist-get s :pid)))
        (push s out))
       (t (push s keep))))
    (setq cmacs-gowl-stage-tools--spawns (nreverse keep))
    (nreverse out)))

;;;; Undo records

(defun cmacs-gowl-stage-tools--capture-spawn (&rest _args)
  "Close the staged windows of the process `stage_spawn' started."
  (list :kind 'gowl-stage-spawn
        :object nil
        :summary "close the staged windows of the process the call started"
        :after (lambda (rec result)
                 (when (and (stringp result)
                            (string-match "(pid \\([0-9]+\\))" result))
                   (let ((pid (string-to-number (match-string 1 result))))
                     (append (list :pid pid
                                   :summary (format "close the staged windows of process %d" pid))
                             rec))))
        :inverse (lambda (rec)
                   (let* ((pid (plist-get rec :pid))
                          (mine (cl-remove-if-not
                                 (lambda (c)
                                   (memq pid (cmacs-gowl-stage--ancestors
                                              (ignore-errors (gowl-client-pid c)))))
                                 (gowl-staged-clients))))
                     (unless mine
                       (cmacs-brigade-undo--stale
                        "process %d has no staged window open" pid))
                     (mapc #'gowl-close-client mine)))))

(defun cmacs-gowl-stage-tools--capture-resize (id &rest _args)
  "Put staged window ID back at the size it had before the resize."
  (let* ((client (cmacs-gowl-stage-find id))
         (info (and client (gowl-stage-info client))))
    (if (null info)
        '(irreversible "the window is not staged")
      (let ((w (plist-get info :width)) (h (plist-get info :height)))
        (list :kind 'gowl-stage-resize
              :object client
              :summary (format "resize staged window %s back to %sx%s" id w h)
              :inverse (lambda (_rec)
                         (unless (ignore-errors (gowl-client-staged-p client))
                           (cmacs-brigade-undo--stale
                            "staged window %s is no longer staged" id))
                         (gowl-stage-resize client w h)))))))

;;;; The tools

(cmacs-brigade-deftool stage-spawn
    "Start a GUI program on a stage: it runs in the person's session (their files, clipboard, logins) but on no screen, so you can work in it without taking their pointer or focus.  Returns its pid; its window appears in stage_windows a moment later.  When you are done, call stage_ready -- the person decides when to look.  Only windows of the process you start (and its children) are staged.  A single-instance program -- a browser already running with its default profile, xdg-open, gio open, emacsclient, a file manager, an editor -- hands the request to the copy the person is running and exits, and THAT window opens on the person's screen in their session.  So start a separate instance: for Firefox/LibreWolf pass --new-instance --profile with a directory of your own; for Chromium-based browsers --user-data-dir.  stage_windows says when a program you started exited without a staged window."
    ((command string "The command line to run (no shell), e.g. \"librewolf --new-instance --profile /tmp/agent-browser https://example.org\"")
     (width integer "Stage width in pixels (64..4000, default 1280)" :optional t)
     (height integer "Stage height in pixels (64..4000, default 800)" :optional t))
  :group 'stage :destructive t
  :undo 'cmacs-gowl-stage-tools--capture-spawn
  (let ((owner (cmacs-gowl-stage-tools--owner)))
    (cmacs-gowl-stage-tools--available)
    ;; :every -- stage every window the program maps, not only its
    ;; first.  With only the first staged, Ctrl+N in a staged browser
    ;; mapped a real window on the person's screen and took their focus.
    (let ((pid (cmacs-gowl-stage-spawn command :width width :height height
                                       :owner owner :every t)))
      ;; Remembered until a window of it is staged, so stage_windows can
      ;; say when the program handed off to a copy already running.
      (push (list :pid pid :owner owner :command command
                  :time (float-time))
            cmacs-gowl-stage-tools--spawns)
      (format "Started %s staged (pid %d).  It may take a moment to open its window; stage_windows shows it."
              command pid))))

(cmacs-brigade-deftool stage-windows
    "List your staged windows as JSON: id, program, title, stage size, whether you marked it ready, and your note.  Only windows you opened (or were given) are listed."
    ()
  :group 'stage
  (let ((owner (cmacs-gowl-stage-tools--owner)))
    (cmacs-gowl-stage-tools--available)
    (let* ((rows
            (delq nil
                  (mapcar
                   (lambda (c)
                     (let* ((info (cmacs-gowl-stage--info c))
                            ;; With the pid, as stage_screenshot asks: a
                            ;; rule on :pid applies to the listing too.
                            (shown (if (fboundp 'cmacs-redact-window)
                                       (cmacs-redact-window
                                        (alist-get 'app-id info)
                                        (alist-get 'title info)
                                        (ignore-errors (gowl-client-pid c)))
                                     (cons (alist-get 'app-id info)
                                           (alist-get 'title info)))))
                       ;; An excluded window is left out, not listed
                       ;; with blank names, as the gowl_* tools do.
                       (when shown
                         (let ((stage (gowl-stage-info c)))
                           `((id . ,(alist-get 'id info))
                             (app_id . ,(car shown))
                             (title . ,(cdr shown))
                             (width . ,(plist-get stage :width))
                             (height . ,(plist-get stage :height))
                             (ready . ,(if (plist-get stage :ready) t :json-false))
                             (note . ,(plist-get stage :note)))))))
                   (cmacs-gowl-stage-windows owner))))
           (handoffs (and (null rows)
                          (cmacs-gowl-stage-tools--take-handoffs owner))))
      (if (and (null rows) handoffs)
          ;; Nothing to list, and the reason is known: say it rather
          ;; than answer [] and leave the agent to retry the spawn.
          (error "you have no staged windows.  %s exited without opening a staged window: a single-instance program hands the request to the copy the person is running, which shows it on THEIR screen.  Start a separate instance instead (Firefox/LibreWolf: --new-instance --profile DIR; Chromium: --user-data-dir=DIR)"
                 (mapconcat (lambda (s)
                              (format "Process %d (%s)" (plist-get s :pid)
                                      (plist-get s :command)))
                            handoffs ", "))
        ;; A vector, so no windows is [] and not null.
        (json-encode (vconcat rows))))))

(cmacs-brigade-deftool stage-screenshot
    "Take a picture of one of your staged windows.  Returns the path of a PNG file and its size; the coordinates stage_click and the other stage tools take are pixels in that picture, 0,0 at its top-left."
    ((id integer "The staged window's id, from stage_windows"))
  :group 'stage
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id))
         (info (cmacs-gowl-stage--info client)))
    (when (and (fboundp 'cmacs-redact-window)
               (null (cmacs-redact-window (alist-get 'app-id info)
                                          (alist-get 'title info)
                                          (ignore-errors (gowl-client-pid client)))))
      (error "this window may not be shown to a model (the person's redaction rules exclude it)"))
    (pcase-let ((`(,file ,w ,h) (cmacs-gowl-stage-screenshot client)))
      (format "Staged window %d, %dx%d pixels, saved as %s." id w h file))))

(cmacs-brigade-deftool stage-click
    "Click in one of your staged windows, at a pixel of its picture.  The person's own pointer does not move."
    ((id integer "The staged window's id")
     (x integer "Pixels from the left edge of the picture")
     (y integer "Pixels from the top edge of the picture")
     (button string "Which button" :optional t :default "left"
             :enum ("left" "right" "middle"))
     (count integer "2 for a double click, 3 for a triple" :optional t :default 1))
  :group 'stage :destructive t
  :undo '(irreversible "a click reaches the program and cannot be taken back")
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id)))
    (cmacs-gowl-stage-tools--deliver
     (gowl-stage-pointer client
                         (list (list :type 'click :x x :y y
                                     :button (intern (or button "left"))
                                     :count (or count 1))))
     (format "Clicked %s at %d, %d in window %d" (or button "left") x y id))))

(cmacs-brigade-deftool stage-drag
    "Press at one point of a staged window, move to another and let go -- one drag the program sees whole (selecting text, moving a slider, dragging a file)."
    ((id integer "The staged window's id")
     (x1 integer "Where the press starts, from the left")
     (y1 integer "Where the press starts, from the top")
     (x2 integer "Where it is let go, from the left")
     (y2 integer "Where it is let go, from the top")
     (button string "Which button" :optional t :default "left"
             :enum ("left" "right" "middle")))
  :group 'stage :destructive t
  :undo '(irreversible "a drag reaches the program and cannot be taken back")
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id))
         (b (intern (or button "left")))
         (steps 8)
         (moves (cl-loop for i from 1 to steps
                         collect (list :type 'move
                                       :x (+ x1 (/ (* (- x2 x1) i) steps))
                                       :y (+ y1 (/ (* (- y2 y1) i) steps))))))
    (cmacs-gowl-stage-tools--deliver
     (gowl-stage-pointer client
                         (append (list (list :type 'down :x x1 :y y1 :button b))
                                 moves
                                 (list (list :type 'up :button b))))
     (format "Dragged from %d, %d to %d, %d in window %d" x1 y1 x2 y2 id))))

(cmacs-brigade-deftool stage-scroll
    "Scroll the wheel at a pixel of one of your staged windows."
    ((id integer "The staged window's id")
     (x integer "Pixels from the left edge")
     (y integer "Pixels from the top edge")
     (direction string "Which way" :enum ("up" "down" "left" "right"))
     (amount integer "How many notches" :optional t :default 3))
  :group 'stage :destructive t
  :undo '(irreversible "scrolling reaches the program and cannot be taken back")
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id))
         (n (or amount 3)))
    (cmacs-gowl-stage-tools--deliver
     (gowl-stage-pointer client
                         (list (append (list :type 'scroll :x x :y y)
                                       (pcase direction
                                         ("up" (list :dy (- n)))
                                         ("down" (list :dy n))
                                         ("left" (list :dx (- n)))
                                         (_ (list :dx n))))))
     (format "Scrolled %s by %d at %d, %d in window %d" direction n x y id))))

(cmacs-brigade-deftool stage-hover
    "Move the pointer over a pixel of one of your staged windows without clicking (to show a tooltip or open a hover menu)."
    ((id integer "The staged window's id")
     (x integer "Pixels from the left edge")
     (y integer "Pixels from the top edge"))
  :group 'stage :destructive t
  :undo '(irreversible "pointer motion reaches the program and cannot be taken back")
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id)))
    (cmacs-gowl-stage-tools--deliver
     (gowl-stage-pointer client (list (list :type 'move :x x :y y)))
     (format "Pointer at %d, %d in window %d" x y id))))

(cmacs-brigade-deftool stage-key
    "Press one key or key combination in one of your staged windows.  Keys are XKB names: Return, Escape, Tab, BackSpace, space, F5, a.  Combinations join with +: Ctrl+s, Alt+F4, Ctrl+Shift+t."
    ((id integer "The staged window's id")
     (key string "The key or combination"))
  :group 'stage :destructive t
  :undo '(irreversible "a key reaches the program and cannot be taken back")
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id)))
    (cmacs-gowl-stage-tools--deliver
     (gowl-client-send-key client key)
     (format "Pressed %s in window %d" key id))))

(cmacs-brigade-deftool stage-type
    "Type text into one of your staged windows, as if at its keyboard.  Click the field you mean first."
    ((id integer "The staged window's id")
     (text string "The text to type"))
  :group 'stage :destructive t
  :undo '(irreversible "typed text reaches the program and cannot be taken back")
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id))
         (sent (gowl-client-type-text client text)))
    (cmacs-gowl-stage-tools--deliver
     sent (format "Typed %s characters into window %d" sent id))))

(cmacs-brigade-deftool stage-resize
    "Resize one of your staged windows (64..4000 pixels each way).  Take a new picture afterwards: the program lays itself out again."
    ((id integer "The staged window's id")
     (width integer "New width")
     (height integer "New height"))
  :group 'stage :destructive t
  :undo (cmacs-gowl-stage-tools--capture-resize id)
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id)))
    (gowl-stage-resize client width height)
    (format "Window %d is now %dx%d." id width height)))

(cmacs-brigade-deftool stage-ready
    "Say one of your staged windows is ready for the person to see, with a sentence about what is in it.  Nothing moves: they get a notification and decide when to look.  Call it once, when the work is really done."
    ((id integer "The staged window's id")
     (note string "What is ready, in one sentence, for the person"))
  :group 'stage
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id)))
    (gowl-stage-ready client note)
    (format "Window %d is marked ready; the person has been told." id)))

(cmacs-brigade-deftool stage-close
    "Close one of your staged windows, as its close button would.  The program may ask to save first; take a picture to see."
    ((id integer "The staged window's id"))
  :group 'stage :destructive t
  :undo '(irreversible "a closed program cannot be reopened as it was")
  (let* ((owner (cmacs-gowl-stage-tools--owner))
         (client (cmacs-gowl-stage-tools--window owner id)))
    (gowl-close-client client)
    (format "Asked window %d to close." id)))

(provide 'cmacs-gowl-stage-tools)

;;; cmacs-gowl-stage-tools.el ends here
