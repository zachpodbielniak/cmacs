;;; cmacs-clawtilla-fleet.el --- The fleet, as a buffer -*- lexical-binding: t; -*-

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

;; The GTK client's sidebar, as a magit-shaped buffer: collapsible
;; sections, a transient of every action, and one keystroke to the thing
;; under point.
;;
;; Teams come from `team.list' and agents from `agent.list', which
;; already returns them grouped by team -- so the grouping here is the
;; daemon's rather than one this client invented, and an agent that
;; belongs to no team is a group the daemon describes too.  The counts
;; beside a team name come from `clawt_team_tally', not from counting
;; the rows on screen: three clients counting the same thing is three
;; chances to disagree about what "active" means.
;;
;; Every team gets a heading, including an empty one.  A team somebody
;; made and has not filled is exactly the team they are about to drag
;; somebody into, and a client that hides it until it has a member makes
;; that impossible.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'transient)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-clawtilla-alerts)
(require 'cmacs-clawtilla-face)
(require 'cmacs-clawtilla-federation)

(declare-function cmacs-clawtilla--activity-label "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla--team-tally "cmacs-clawtilla-defuns.c")
(declare-function cmacs-clawtilla-chat "cmacs-clawtilla-chat")
(declare-function cmacs-clawtilla-agent "cmacs-clawtilla-agent")

(defcustom cmacs-clawtilla-fleet-no-team-first t
  "Whether agents belonging to no team are drawn above the teams.

The unfiled agents are the ones with no lead to answer for them, so
they are the rows most likely to be wanted and the easiest to lose:
they sit after every team, which on a fleet of any size means below
the fold.  Nil restores the daemon's own order, teams first."
  :type 'boolean
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-fleet-show-descriptions t
  "Whether an agent's description is drawn under its name.

Off puts it on the pointer instead, which is the same choice the GTK
client offers: a fleet of thirty with a sentence each is a buffer you
scroll rather than read."
  :type 'boolean
  :group 'cmacs-clawtilla)

(defvar-local cmacs-clawtilla-fleet--agents nil)
(defvar-local cmacs-clawtilla-fleet--agents-json nil
  "The agents array exactly as the daemon sent it.")
(defvar-local cmacs-clawtilla-fleet--agents-faithful nil
  "`cmacs-clawtilla-fleet--agents-json' parsed with null and false kept.")
(defvar-local cmacs-clawtilla-fleet--teams nil)
(defvar-local cmacs-clawtilla-fleet--rooms nil)
(defvar-local cmacs-clawtilla-fleet--warnings nil)
(defvar-local cmacs-clawtilla-fleet--teams-json nil
  "The teams array exactly as the daemon sent it.")
(defvar-local cmacs-clawtilla-fleet--fleets-json nil
  "The linked fleets of `agent.list', exactly as the daemon sent them.")


;;;; The mark of a waiting agent.

(defcustom cmacs-clawtilla-fleet-animate-waiting t
  "Whether the mark beside a waiting agent moves.
The frames are libclawt's, the ones every clawtilla client shows."
  :type 'boolean
  :group 'cmacs-clawtilla)

(defvar cmacs-clawtilla-fleet--dots-tick 0
  "How many frames of the waiting mark have been shown.")

(defvar cmacs-clawtilla-fleet--dots-timer nil
  "The timer moving the waiting marks, while there is one to move.")

(defun cmacs-clawtilla-fleet--dots ()
  "Return the waiting mark's current frame, always as wide.
One frame has no dot at all.  It is still drawn as spaces: a mark of no
characters has nowhere to hold the property that has it move, and the
words after it would jump."
  (string-pad (or (cmacs-clawtilla-ask "roster-dots"
                                       :tick cmacs-clawtilla-fleet--dots-tick)
                  "")
              4))

(defun cmacs-clawtilla-fleet--dots-buffers ()
  "Return the fleet buffers on screen that show a waiting mark."
  (seq-filter (lambda (buffer)
                (with-current-buffer buffer
                  (and (derived-mode-p 'cmacs-clawtilla-fleet-mode)
                       (get-buffer-window buffer 'visible)
                       (text-property-any (point-min) (point-max)
                                          'cmacs-clawtilla-dots t))))
              (buffer-list)))

(defun cmacs-clawtilla-fleet--dots-step ()
  "Show the next frame of every waiting mark, or stop when there is none.
Only a display property moves: the rows are not drawn again."
  (let ((buffers (cmacs-clawtilla-fleet--dots-buffers)))
    (if (null buffers)
        (cmacs-clawtilla-fleet--dots-stop)
      (cl-incf cmacs-clawtilla-fleet--dots-tick)
      (let ((frame (cmacs-clawtilla-fleet--dots)))
        (dolist (buffer buffers)
          (with-current-buffer buffer
            (with-silent-modifications
              (let ((pos (point-min)) end)
                (while (setq pos (text-property-any pos (point-max)
                                                    'cmacs-clawtilla-dots t))
                  (setq end (or (next-single-property-change
                                 pos 'cmacs-clawtilla-dots)
                                (point-max)))
                  (put-text-property pos end 'display frame)
                  (setq pos end))))))))))

(defun cmacs-clawtilla-fleet--dots-stop ()
  "Stop moving the waiting marks."
  (when (timerp cmacs-clawtilla-fleet--dots-timer)
    (cancel-timer cmacs-clawtilla-fleet--dots-timer))
  (setq cmacs-clawtilla-fleet--dots-timer nil))

(defun cmacs-clawtilla-fleet--dots-start (&rest _)
  "Move the waiting marks if one is on screen and nothing does yet."
  (when (and cmacs-clawtilla-fleet-animate-waiting
             (null cmacs-clawtilla-fleet--dots-timer)
             (not noninteractive)
             (cmacs-clawtilla-fleet--dots-buffers))
    (setq cmacs-clawtilla-fleet--dots-timer
          (run-at-time 0.3 0.3 #'cmacs-clawtilla-fleet--dots-step))))

;; A fleet buffer that comes back on screen has its marks move again.
(add-hook 'window-buffer-change-functions
          #'cmacs-clawtilla-fleet--dots-start)


;;;; Drawing.

(defun cmacs-clawtilla-fleet--agent-line (agent)
  "Return the display line for AGENT."
  (let* ((name (or (alist-get 'name agent) (alist-get 'id agent)))
         (state (alist-get 'state agent))
         (busy (alist-get 'busy agent))
         (peer (alist-get 'peer agent))
         (room (alist-get 'dm_room agent))
         (depth (or (alist-get 'mailbox_depth agent) 0))
         (unread (and room (cmacs-clawtilla-unread-count room)))
         (muted (cmacs-clawtilla-agent-muted-p cmacs-clawtilla-connection
                                               (alist-get 'id agent)))
         (failover (cmacs-clawtilla-fleet--failover-badge agent))
         (raw (cmacs-clawtilla-fleet--agent-json agent))
         (ephemeral (and raw (eq t (alist-get 'ephemeral agent))
                         (cmacs-clawtilla-ask-parsed
                          "ephemeral-badge" :agent (cons :json raw))))
         (waiting (and raw (cmacs-clawtilla-ask
                            "waiting" :agent (cons :json raw))))
         ;; The mark beside a waiting row and what hovering over it says.
         (roster (and raw (cmacs-clawtilla-ask-parsed
                           "roster-agent" :agent (cons :json raw))))
         (pressure (and raw (cmacs-clawtilla-ask
                             "container-pressure"
                             :id (alist-get 'id agent)
                             :agent (cons :json raw))))
         (face (cmacs-clawtilla-face-string agent))
         (activity (cmacs-clawtilla--activity-label busy peer))
         (parts nil))
    (when (eq t (alist-get 'chief_of_staff agent))
      (push (cmacs-clawtilla-badge "chief") parts))
    (when (equal (alist-get 'team_role agent) "lead")
      (push (cmacs-clawtilla-badge "lead") parts))
    ;; Its own tools run inside its computer (`computer.confine_tools').
    (when (eq t (alist-get 'confine_tools agent))
      (when-let* ((words (cmacs-clawtilla-ask-parsed "confine-tools")))
        (push (propertize (cmacs-clawtilla-badge (alist-get 'badge words))
                          'help-echo (alist-get 'explanation words))
              parts)))
    (when ephemeral
      (push (propertize "ephemeral"
                        'face (cmacs-clawtilla-page-tone-face
                               (alist-get 'tone ephemeral))
                        'help-echo (alist-get 'tooltip ephemeral))
            parts))
    (concat
     (and face (concat face " "))
     (propertize name 'face 'cmacs-clawtilla-agent)
     (when parts (concat " " (string-join (nreverse parts) " ")))
     "  "
     (propertize (or state "?")
                 'face (cmacs-clawtilla-state-face
                        (if (eq t busy) "busy" state)))
     ;; The activity sentence, when there is one.  Asked of the library
     ;; rather than assembled: the CLI rendered neither `busy' nor
     ;; `peer' for as long as they existed, and the web client dropped
     ;; `peer' on the floor.
     (when activity (concat "  " (cmacs-clawtilla-dim activity)))
     ;; Waiting on its own background work, which is neither working nor
     ;; idle: what on, and since when.
     (when (or waiting (equal (alist-get 'activity roster) "waiting"))
       (concat "  "
               (propertize (cmacs-clawtilla-fleet--dots)
                           'face 'cmacs-clawtilla-busy
                           'cmacs-clawtilla-dots t
                           'help-echo (alist-get 'tip roster))
               " "
               (propertize (or waiting (alist-get 'label roster) "")
                           'face 'cmacs-clawtilla-busy
                           'help-echo (alist-get 'tip roster))))
     (when pressure
       (concat "  " (propertize pressure 'face 'cmacs-clawtilla-error)))
     ;; Running on a fallback model, in the library's words: the row
     ;; would otherwise say "running" about an agent that is not on the
     ;; model anybody chose for it.
     (when failover
       (concat "  " (propertize failover 'face 'cmacs-clawtilla-busy)))
     ;; A muted agent keeps its count, dimmed: what a mute takes away is
     ;; the interruption, not the knowledge that something is there.
     (when (and unread (> unread 0))
       (concat "  " (propertize (format "%d" unread)
                                'face (if muted 'cmacs-clawtilla-dim
                                        'cmacs-clawtilla-unread))))
     (when muted (concat "  " (cmacs-clawtilla-dim "muted")))
     (when (> depth 0)
       (concat "  " (cmacs-clawtilla-dim (format "%d queued" depth)))))))

(defun cmacs-clawtilla-fleet--failover-badge (agent)
  "Return AGENT's failover badge in libclawt's words, or nil.

`clawt_failover_sidebar_badge', given the agent's `failover' object as
the daemon sent it -- so it is cut out of the raw listing rather than
re-encoded from the parsed one."
  (when (alist-get 'failover agent)
    (let ((text (cmacs-clawtilla-fleet--agent-json agent 'failover)))
      (and text
           (alist-get 'sidebar
                      (cmacs-clawtilla-ask-parsed
                       "failover" :failover (cons :json text)))))))

(defun cmacs-clawtilla-fleet--agent-json (agent &rest path)
  "Return AGENT, or PATH within it, as the daemon sent it, or nil."
  (when cmacs-clawtilla-fleet--agents-json
    (let ((entry (seq-find (lambda (entry)
                             (equal (alist-get 'id entry)
                                    (alist-get 'id agent)))
                           (or cmacs-clawtilla-fleet--agents-faithful
                               (setq cmacs-clawtilla-fleet--agents-faithful
                                     (cmacs-clawtilla-faithful
                                      cmacs-clawtilla-fleet--agents-json))))))
      (cmacs-clawtilla-faithful-text
       (apply #'cmacs-clawtilla-faithful-get entry path)))))

(defun cmacs-clawtilla-fleet--insert-agent (agent level)
  "Insert AGENT at LEVEL."
  (cmacs-clawtilla-insert-section
   :type 'agent :value agent :level level
   :heading (cmacs-clawtilla-fleet--agent-line agent)
   :foldable nil)
  (when-let* ((description (and cmacs-clawtilla-fleet-show-descriptions
                                (alist-get 'description agent))))
    (let ((start (point)))
      (insert (make-string (* 2 (1+ level)) ?\s)
              (cmacs-clawtilla-dim description) "\n")
      ;; The description belongs to its agent, so a command run with
      ;; point on it acts on the agent rather than on nothing.
      (cmacs-clawtilla-ui--claim
       start (point)
       (list :type 'agent :value agent
             :identity (cmacs-clawtilla-ui--identity 'agent agent)
             :level level :foldable nil)))))

(defun cmacs-clawtilla-fleet--team-heading (team)
  "Return the heading line for TEAM."
  (let* ((tally (cmacs-clawtilla--parse
                 ;; The RAW agents array, not a re-serialisation of the
                 ;; parsed one.  json-parse-string maps null to nil and
                 ;; json-serialize writes nil back as `{}', so a round
                 ;; trip turns `"team": null' -- which every agent in no
                 ;; team has -- into an empty OBJECT, and the tally then
                 ;; logged a json-glib CRITICAL on every redraw.  The
                 ;; counts stayed right, which is why it was invisible.
                 (cmacs-clawtilla--team-tally
                  (or cmacs-clawtilla-fleet--agents-json "[]")
                  (alist-get 'id team))))
         (total (or (alist-get 'total tally) 0))
         (running (or (alist-get 'running tally) 0))
         ;; Working and waiting are two things, and the words are
         ;; libclawt's (`clawt_roster_team_text').
         (doing (cmacs-clawtilla-ask
                 "roster-team" :team (alist-get 'id team)
                 :agents (cons :json (or cmacs-clawtilla-fleet--agents-json
                                         "[]")))))
    (concat
     (propertize (or (alist-get 'name team) (alist-get 'id team))
                 'face 'cmacs-clawtilla-team)
     "  "
     (cmacs-clawtilla-dim
      (if (zerop total)
          "empty"
        (format "%d/%d up%s" running total
                (if (member doing '(nil "")) "" (concat ", " doing)))))
     ;; Members that live in another fleet.
     (let ((remote (and (alist-get 'remote_members team)
                        (cmacs-clawtilla-fleet--team-ask "team-remote"
                                                         team))))
       (if remote (concat "  " (cmacs-clawtilla-dim remote)) ""))
     ;; The jobs the team's tags give it.
     (let ((tags (cmacs-clawtilla-fleet--team-tags team)))
       (if tags (concat "  " (cmacs-clawtilla-dim tags)) "")))))

(defun cmacs-clawtilla-fleet--team-ask (question team)
  "Ask libclawt QUESTION of TEAM as the daemon sent it, or nil."
  (when cmacs-clawtilla-fleet--teams-json
    (let* ((index (seq-position cmacs-clawtilla-fleet--teams team))
           (json (and index
                      (cmacs-clawtilla-faithful-text
                       (cmacs-clawtilla-faithful-get
                        (cmacs-clawtilla-faithful
                         cmacs-clawtilla-fleet--teams-json)
                        index)))))
      (and json (cmacs-clawtilla-ask question :team (cons :json json))))))

(defun cmacs-clawtilla-fleet--team-tags (team)
  "Return TEAM's tags in the library's words, or nil."
  (and (alist-get 'tags team)
       (cmacs-clawtilla-fleet--team-ask "team-tags-label" team)))

(defun cmacs-clawtilla-fleet--agents-in (team-id)
  "Return the agents whose team is TEAM-ID."
  (seq-filter (lambda (agent) (equal (alist-get 'team agent) team-id))
              cmacs-clawtilla-fleet--agents))

(defun cmacs-clawtilla-fleet--draw ()
  "Redraw the fleet buffer."
  (cmacs-clawtilla-fleet--draw-rows)
  (cmacs-clawtilla-fleet--dots-start))

(defun cmacs-clawtilla-fleet--draw-rows ()
  "Write the fleet buffer again."
  (cmacs-clawtilla-ui-preserving
    (let ((conn cmacs-clawtilla-connection))
      (insert (propertize (cmacs-clawtilla-connection-label conn)
                          'face 'cmacs-clawtilla-heading)
              "  "
              (cmacs-clawtilla-dim
               (or (cmacs-clawtilla-connection-describe conn) ""))
              ;; Every count added up, less the muted agents'
              ;; (`clawt_unread_total'), and the bell beside it.
              (let ((unread (cmacs-clawtilla-unread-total conn))
                    (bell (cmacs-clawtilla-notice-badge conn)))
                (concat
                 (if (> unread 0)
                     (concat "  " (propertize (format "%d unread" unread)
                                              'face 'cmacs-clawtilla-unread))
                   "")
                 (if (> bell 0)
                     (concat "  " (propertize (format "! %d" bell)
                                              'face 'cmacs-clawtilla-unread))
                   "")))
              "\n")
      (unless (eq (cmacs-clawtilla-connection-state conn) 'connected)
        (insert (propertize (cmacs-clawtilla-link-notice conn)
                            'face 'cmacs-clawtilla-error)
                "\n"))
      ;; Fleet-wide warnings, which only the whole fleet can see: a
      ;; team whose lead has been removed is not visible from any one
      ;; agent's row.
      (dolist (warning cmacs-clawtilla-fleet--warnings)
        (insert "  " (propertize (format "! %s" warning)
                                 'face 'cmacs-clawtilla-error)
                "\n"))
      (insert "\n")

      ;; Both groups are emitted the same way; only the order varies, so
      ;; the two orders share one body rather than being written twice.
      (cl-flet ((emit-teams
                  ()
                  (dolist (team cmacs-clawtilla-fleet--teams)
                    (cmacs-clawtilla-insert-section
                     :type 'team :value team :level 0 :foldable t
                     :heading (cmacs-clawtilla-fleet--team-heading team)
                     :body (lambda ()
                             (dolist (agent (cmacs-clawtilla-fleet--agents-in
                                             (alist-get 'id team)))
                               (cmacs-clawtilla-fleet--insert-agent agent 1))))
                    (insert "\n")))
                (emit-loose
                  ()
                  (let ((loose (cmacs-clawtilla-fleet--agents-in nil)))
                    (when loose
                      (cmacs-clawtilla-insert-section
                       :type 'team :value "no-team" :level 0 :foldable t
                       :heading (concat (propertize "No team"
                                                    'face 'cmacs-clawtilla-team)
                                        "  "
                                        (cmacs-clawtilla-dim
                                         (format "%d" (length loose))))
                       :body (lambda ()
                               (dolist (agent loose)
                                 (cmacs-clawtilla-fleet--insert-agent agent 1))))
                      (insert "\n")))))
        (if cmacs-clawtilla-fleet-no-team-first
            (progn (emit-loose) (emit-teams))
          (emit-teams)
          (emit-loose)))

      (when cmacs-clawtilla-fleet--fleets-json
        (cmacs-clawtilla-federation-draw-fleets
         cmacs-clawtilla-fleet--fleets-json))

      (when cmacs-clawtilla-fleet--rooms
        (cmacs-clawtilla-insert-section
         :type 'rooms :value "rooms" :level 0 :foldable t
         :heading (propertize "Rooms" 'face 'cmacs-clawtilla-team)
         :body (lambda ()
                 (dolist (room cmacs-clawtilla-fleet--rooms)
                   (let ((unread (cmacs-clawtilla-unread-count
                                  (alist-get 'id room))))
                     (cmacs-clawtilla-insert-section
                      :type 'room :value room :level 1
                      :heading
                      (concat
                       (or (alist-get 'name room) (alist-get 'id room))
                       ;; How many are in it, and whether being in it
                       ;; means answering everything: the thing somebody
                       ;; needs to know before they type in it.
                       (let ((subtitle
                              (cmacs-clawtilla-ask
                               "room-subtitle"
                               :room (alist-get 'id room)
                               :members (length (alist-get 'members room))
                               :require_mention
                               (if (eq t (alist-get 'require_mention room))
                                   t :false))))
                         (if subtitle
                             (concat "  " (cmacs-clawtilla-dim subtitle))
                           ""))
                       (if (> unread 0)
                           (concat "  " (propertize
                                         (format "%d" unread)
                                         'face 'cmacs-clawtilla-unread))
                         "")))))))))))


;;;; Loading.

(defun cmacs-clawtilla-fleet--load (&optional buffer)
  "Refetch everything the fleet buffer draws into BUFFER."
  (let ((buffer (or buffer (current-buffer)))
        (conn (buffer-local-value 'cmacs-clawtilla-connection
                                  (or buffer (current-buffer)))))
    (cmacs-clawtilla-request-raw
     conn "agent.list" nil
     (lambda (json err)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (if err
               (message "clawtilla: %s" err)
             (let ((data (cmacs-clawtilla--parse json)))
               (setq cmacs-clawtilla-fleet--agents
                     (cmacs-clawtilla-get data 'agents))
               ;; The connection keeps the listing too: completion over
               ;; agent ids and the unread rule both want the fleet, and
               ;; neither may ask for it synchronously.
               (setf (cmacs-clawtilla-connection-agents conn)
                     cmacs-clawtilla-fleet--agents)
               ;; Kept as text for anything that goes back to C.
               (setq cmacs-clawtilla-fleet--agents-json
                     (cmacs-clawtilla-member-json json 'agents))
               (setq cmacs-clawtilla-fleet--agents-faithful nil)
               (setq cmacs-clawtilla-fleet--fleets-json
                     (cmacs-clawtilla-member-json json 'fleets))
               (setf (cmacs-clawtilla-connection-fleets-json conn)
                     cmacs-clawtilla-fleet--fleets-json))
             (cmacs-clawtilla-fleet--draw))))))
    (cmacs-clawtilla-request-both
     conn "team.list" nil
     (lambda (data text err)
       (when (and (buffer-live-p buffer) (not err))
         (with-current-buffer buffer
           (setq cmacs-clawtilla-fleet--teams-json
                 (cmacs-clawtilla-member-json text 'teams))
           (setq cmacs-clawtilla-fleet--teams
                 (cmacs-clawtilla-get data 'teams))
           (setq cmacs-clawtilla-fleet--warnings
                 (cmacs-clawtilla-get data 'warnings))
           (cmacs-clawtilla-fleet--draw)))))
    (cmacs-clawtilla-request-both
     conn "room.list" nil
     (lambda (data text err)
       (when (and (buffer-live-p buffer) (not err))
         (with-current-buffer buffer
           (setq cmacs-clawtilla-fleet--rooms
                 (cmacs-clawtilla-get data 'rooms))
           (setf (cmacs-clawtilla-connection-rooms conn)
                 cmacs-clawtilla-fleet--rooms)
           ;; The daemon holds the read marks, so its counts are the
           ;; ones to show -- including after this client was away.
           (let ((cmacs-clawtilla-unread-changed-hook nil))
             (cmacs-clawtilla-unread-seed
              conn (cmacs-clawtilla-member-json text 'rooms)))
           (cmacs-clawtilla-fleet--draw)))))))


;;;; Acting.

(defun cmacs-clawtilla-fleet--agent-id ()
  "Return the id of the agent at point, or signal."
  (let ((agent (cmacs-clawtilla-value-at-point 'agent)))
    (unless agent (user-error "No agent at point"))
    (alist-get 'id agent)))

(defun cmacs-clawtilla-fleet--act (kind &optional extra confirm)
  "Send KIND for the agent at point, with EXTRA in the payload.

CONFIRM, when non-nil, is a question asked first: an action that ends a
turn or removes a machine is not one to discover you have run."
  (let* ((id (cmacs-clawtilla-fleet--agent-id))
         (conn (cmacs-clawtilla-current))
         (buffer (current-buffer)))
    ;; An external agent runs elsewhere: the daemon lists it and routes
    ;; mail to it, and has no process or machine of its to act on.
    (when (and (member kind '("agent.start" "agent.stop" "agent.restart"
                              "agent.reset" "agent.remove"))
               (equal "external" (alist-get 'state
                                            (cmacs-clawtilla-value-at-point
                                             'agent))))
      (user-error "%s runs outside this fleet; it is started and stopped there"
                  id))
    (when (or (null confirm) (yes-or-no-p (format confirm id)))
      (cmacs-clawtilla-request
       conn kind (append (list (cons 'agent id)) extra)
       (lambda (_data err)
         (if err
             (message "clawtilla: %s" err)
           (message "clawtilla: %s %s" id kind)
           (when (buffer-live-p buffer)
             (cmacs-clawtilla-fleet--load buffer))))))))

(defun cmacs-clawtilla-fleet-start ()
  "Start the agent at point."
  (interactive)
  (cmacs-clawtilla-fleet--act "agent.start"))

(defun cmacs-clawtilla-fleet-stop ()
  "Stop the agent at point."
  (interactive)
  (cmacs-clawtilla-fleet--act "agent.stop"))

(defun cmacs-clawtilla-fleet-restart ()
  "Restart the agent at point."
  (interactive)
  (cmacs-clawtilla-fleet--act "agent.restart"))

(defun cmacs-clawtilla-fleet-interrupt ()
  "Interrupt the turn the agent at point is running."
  (interactive)
  (cmacs-clawtilla-fleet--act "agent.interrupt"))

(defun cmacs-clawtilla-fleet-reset ()
  "Reset the agent at point, dropping its session.

Not the same as a restart, and the difference is the whole reason both
exist: a restart brings the same conversation back, a reset is what
makes an identity change take."
  (interactive)
  (cmacs-clawtilla-fleet--act
   "agent.reset" nil "Reset %s, dropping its conversation? "))

(defun cmacs-clawtilla-fleet-remove ()
  "Remove the agent at point."
  (interactive)
  (let* ((id (cmacs-clawtilla-fleet--agent-id))
         (files (yes-or-no-p (format "Remove %s's files as well? " id)))
         ;; Which kinds of machine have something to delete, and what it
         ;; is called, is libclawt's: a host agent is not offered it.
         (delete (cmacs-clawtilla-ask
                  "computer-delete" :agent id
                  :type (alist-get 'computer
                                   (cmacs-clawtilla-value-at-point 'agent))))
         (computer (and delete
                        (yes-or-no-p (concat (string-trim-right delete "[?.]")
                                             "? ")))))
    (when (yes-or-no-p (format "Really remove %s? " id))
      (cmacs-clawtilla-fleet--act "agent.remove"
                                  ;; :false, not nil: nil encodes as {}
                                  ;; and the daemon reads that as unset.
                                  (list (cons 'remove_files (if files t :false))
                                        (cons 'remove_computer
                                              (if computer t :false)))))))

(defun cmacs-clawtilla-fleet-move (direction)
  "Move the agent at point up or down the fleet, per DIRECTION.

Sent as `fleet.reorder' rather than `agent.reorder', because a reorder
is a RENUMBERING of the whole list and the list holds rooms as well as
agents.  A frame carrying only the agents would number them from ten
while the rooms kept whatever they had, and the two scales would
interleave in a way nobody asked for."
  (let* ((agent (cmacs-clawtilla-value-at-point 'agent))
         (id (and agent (alist-get 'id agent)))
         (entries (append
                   (mapcar (lambda (a) (format "a:%s" (alist-get 'id a)))
                           cmacs-clawtilla-fleet--agents)
                   (mapcar (lambda (r) (format "r:%s" (alist-get 'id r)))
                           cmacs-clawtilla-fleet--rooms)))
         (key (format "a:%s" id))
         (position (seq-position entries key))
         (buffer (current-buffer)))
    (unless id (user-error "No agent at point"))
    (unless position (user-error "That agent is not in the list"))
    (let ((target (+ position direction)))
      (when (and (>= target 0) (< target (length entries)))
        (setq entries (delete key entries))
        (setq entries (append (seq-take entries target)
                              (list key)
                              (seq-drop entries target)))
        (cmacs-clawtilla-request
         (cmacs-clawtilla-current) "fleet.reorder"
         (list (cons 'entries (string-join entries ",")))
         (lambda (_data err)
           (if err
               (message "clawtilla: %s" err)
             (when (buffer-live-p buffer)
               (cmacs-clawtilla-fleet--load buffer)))))))))

(defun cmacs-clawtilla-fleet-move-up ()
  "Move the agent at point earlier in the fleet."
  (interactive)
  (cmacs-clawtilla-fleet-move -1))

(defun cmacs-clawtilla-fleet-move-down ()
  "Move the agent at point later in the fleet."
  (interactive)
  (cmacs-clawtilla-fleet-move 1))

(defun cmacs-clawtilla-fleet-visit ()
  "Open what is at point: an agent's chat, or a room."
  (interactive)
  (let ((section (cmacs-clawtilla-section-at-point)))
    (pcase (and section (plist-get section :type))
      ('agent (cmacs-clawtilla-chat (cmacs-clawtilla-current)
                                    (plist-get section :value)))
      ('room (cmacs-clawtilla-chat (cmacs-clawtilla-current)
                                   nil (plist-get section :value)))
      ('fed-agent (cmacs-clawtilla-federation-open-agent
                   (cmacs-clawtilla-current) (plist-get section :value)))
      (_ (user-error "Nothing to open here")))))

(declare-function cmacs-clawtilla-board "cmacs-clawtilla-board")

(defun cmacs-clawtilla-fleet-board ()
  "Open the board of the agent at point."
  (interactive)
  (cmacs-clawtilla-board (cmacs-clawtilla-fleet--agent-id)
                         (cmacs-clawtilla-current)))

(defun cmacs-clawtilla-fleet-describe ()
  "Open the agent at point's own page."
  (interactive)
  (cmacs-clawtilla-agent (cmacs-clawtilla-current)
                         (cmacs-clawtilla-value-at-point 'agent)))


(defun cmacs-clawtilla-fleet-filter ()
  "Filter the linked fleets drawn here: by health, tier, owner or tag."
  (interactive)
  (unless cmacs-clawtilla-fleet--fleets-json
    (user-error "No fleet is linked with this one"))
  (when (cmacs-clawtilla-federation-filter cmacs-clawtilla-fleet--fleets-json)
    (cmacs-clawtilla-fleet--draw)))

(defun cmacs-clawtilla-fleet-reap (&optional force)
  "End the ephemeral agent at point; with FORCE, dropping its open work."
  (interactive "P")
  (let ((agent (cmacs-clawtilla-value-at-point 'agent)))
    (unless (eq t (alist-get 'ephemeral agent))
      (user-error "Only an ephemeral agent is reaped; D removes any other"))
    (cmacs-clawtilla-fleet--act
     "agent.reap" (list (cons 'force (if force t :false)))
     (if force "End %s now, dropping its open work? "
       "End %s? "))))


;;;; The menu.

(transient-define-prefix cmacs-clawtilla-fleet-menu ()
  "Everything the fleet buffer can do."
  ["Agent at point"
   [("RET" "open chat" cmacs-clawtilla-fleet-visit)
    ("o" "agent page" cmacs-clawtilla-fleet-describe)
    ("b" "their board" cmacs-clawtilla-fleet-board)]
   [("s" "start" cmacs-clawtilla-fleet-start)
    ("S" "stop" cmacs-clawtilla-fleet-stop)
    ("R" "restart" cmacs-clawtilla-fleet-restart)]
   [("i" "interrupt turn" cmacs-clawtilla-fleet-interrupt)
    ("!" "reset session" cmacs-clawtilla-fleet-reset)
    ("D" "remove" cmacs-clawtilla-fleet-remove)]
   [("m" "mark as read" cmacs-clawtilla-fleet-mark-read)
    ("A" "mark everything read" cmacs-clawtilla-fleet-mark-all-read)
    ("z" "mute / unmute" cmacs-clawtilla-fleet-toggle-mute)]
   [("v" "face" cmacs-clawtilla-face-pick)
    ("X" "end an ephemeral agent" cmacs-clawtilla-fleet-reap)]]
  ["Fleet"
   [("c" "create agent" cmacs-clawtilla-agent-create)
    ("I" "import agent" cmacs-clawtilla-agent-import)]
   [("h" "hold fleet" cmacs-clawtilla-fleet-hold)
    ("H" "resume fleet" cmacs-clawtilla-fleet-resume)]
   [("M-p" "move up" cmacs-clawtilla-fleet-move-up)
    ("M-n" "move down" cmacs-clawtilla-fleet-move-down)]
   [("P" "linked fleets" cmacs-clawtilla-federation)
    ("p" "filter them" cmacs-clawtilla-fleet-filter)]
   [("gr" "refresh" cmacs-clawtilla-refresh)
    ("q" "quit" quit-window)]])

(defun cmacs-clawtilla-fleet--room-at-point ()
  "Return the room of the row at point: a room's own, or an agent's with you."
  (let ((section (cmacs-clawtilla-section-at-point)))
    (pcase (plist-get section :type)
      ('agent (alist-get 'dm_room (plist-get section :value)))
      ('room (alist-get 'id (plist-get section :value))))))

(defun cmacs-clawtilla-fleet-mark-read ()
  "Mark the conversation at point read, for every client.

Says what it cleared in the library's words (`clawt_agent_menu_read_label')."
  (interactive)
  (let ((room (or (cmacs-clawtilla-fleet--room-at-point)
                  (user-error "No conversation at point"))))
    (message "clawtilla: %s"
             (or (cmacs-clawtilla-ask
                  "menu-read-label"
                  :unread (cmacs-clawtilla-unread-count room))
                 "marked read"))
    (cmacs-clawtilla-mark-read room (cmacs-clawtilla-current))))

(defun cmacs-clawtilla-fleet-mark-all-read ()
  "Mark every conversation and alert read, as `clawtilla room read --all'."
  (interactive)
  (cmacs-clawtilla-mark-all-read (cmacs-clawtilla-current)))

(defun cmacs-clawtilla-fleet-toggle-mute ()
  "Mute the agent at point's notifications, or unmute them.

One command that flips, as the GTK menu's one item does: a mute is a
state, and the label read back is the thing now offered to undo."
  (interactive)
  (let* ((conn (cmacs-clawtilla-current))
         (id (cmacs-clawtilla-fleet--agent-id))
         (muted (cmacs-clawtilla-agent-muted-p conn id)))
    (cmacs-clawtilla-set-agent-muted conn id (not muted))
    (message "clawtilla: %s: now offers \"%s\"" id
             (or (cmacs-clawtilla-ask "menu-mute-label"
                                      :muted (if muted :false t))
                 (if muted "mute" "unmute")))))

(defun cmacs-clawtilla-fleet-hold ()
  "Pause the whole fleet."
  (interactive)
  (cmacs-clawtilla-request (cmacs-clawtilla-current) "control.pause" nil
                           (lambda (_d e)
                             (message "clawtilla: %s" (or e "fleet held")))))

(defun cmacs-clawtilla-fleet-resume ()
  "Resume the whole fleet."
  (interactive)
  (cmacs-clawtilla-request (cmacs-clawtilla-current) "control.resume" nil
                           (lambda (_d e)
                             (message "clawtilla: %s" (or e "fleet resumed")))))


;;;; The mode.

(defvar cmacs-clawtilla-fleet-mode-map
  (let ((map (make-sparse-keymap)))
    (cmacs-clawtilla-define-common-keys map)
    (define-key map (kbd "RET") #'cmacs-clawtilla-fleet-visit)
    (define-key map (kbd "o") #'cmacs-clawtilla-fleet-describe)
    (define-key map (kbd "s") #'cmacs-clawtilla-fleet-start)
    (define-key map (kbd "S") #'cmacs-clawtilla-fleet-stop)
    (define-key map (kbd "R") #'cmacs-clawtilla-fleet-restart)
    (define-key map (kbd "i") #'cmacs-clawtilla-fleet-interrupt)
    (define-key map (kbd "!") #'cmacs-clawtilla-fleet-reset)
    (define-key map (kbd "D") #'cmacs-clawtilla-fleet-remove)
    (define-key map (kbd "m") #'cmacs-clawtilla-fleet-mark-read)
    (define-key map (kbd "A") #'cmacs-clawtilla-fleet-mark-all-read)
    (define-key map (kbd "z") #'cmacs-clawtilla-fleet-toggle-mute)
    (define-key map (kbd "M-p") #'cmacs-clawtilla-fleet-move-up)
    (define-key map (kbd "M-n") #'cmacs-clawtilla-fleet-move-down)
    (define-key map (kbd "v") #'cmacs-clawtilla-face-pick)
    (define-key map (kbd "X") #'cmacs-clawtilla-fleet-reap)
    (define-key map (kbd "P") #'cmacs-clawtilla-federation)
    (define-key map (kbd "p") #'cmacs-clawtilla-fleet-filter)
    (define-key map (kbd "?") #'cmacs-clawtilla-fleet-menu)
    map)
  "Keymap for `cmacs-clawtilla-fleet-mode'.")

(define-derived-mode cmacs-clawtilla-fleet-mode special-mode "Clawtilla"
  "Major mode for the clawtilla fleet."
  :group 'cmacs-clawtilla
  (setq-local cmacs-clawtilla-refresh-function
              (lambda () (cmacs-clawtilla-fleet--load (current-buffer))))
  (cmacs-clawtilla-face-mode 1)
  (setq-local truncate-lines t))

;;;###autoload
(defun cmacs-clawtilla-fleet (&optional conn)
  "Show the fleet on CONN."
  (interactive)
  (let* ((conn (or conn
                   (if cmacs-clawtilla-connections
                       (cmacs-clawtilla-current)
                     (call-interactively #'cmacs-clawtilla-connect))))
         (buffer (cmacs-clawtilla-buffer
                  conn
                  (format "*clawtilla: %s*"
                          (or (cmacs-clawtilla-connection-name conn)
                              "fleet")))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'cmacs-clawtilla-fleet-mode)
        (cmacs-clawtilla-fleet-mode))
      (setq-local cmacs-clawtilla-connection conn)
      (cmacs-clawtilla-fleet--load buffer))
    (cmacs-clawtilla-display buffer)))

(defun cmacs-clawtilla-fleet--on-event (conn kind data)
  "Redraw any fleet buffer for CONN when KIND in DATA changes it."
  ;; Matched against the kinds the daemon actually publishes, which are
  ;; not all `family.verb': a message arrives as plain `message', and a
  ;; mailbox change as `mailbox.queued'.  An agent's row shows its state,
  ;; its activity AND its queue depth, so all three move it.
  (when (string-match-p
         (rx bos (or "agent" "team" "room" "control" "fleet" "message"
                     "mailbox" "daemon" "turn" "federation.peer"
                     "federation.roster" "federation.presence"
                     "wait.changed"))
         kind)
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and (derived-mode-p 'cmacs-clawtilla-fleet-mode)
                   (eq cmacs-clawtilla-connection conn))
          ;; Refetched rather than patched from the event.  An event says
          ;; what changed, not what everything now is, and a client that
          ;; edits its own copy drifts from the daemon in exactly the
          ;; cases nobody is watching.
          (cmacs-clawtilla-fleet--load buffer)))))
  (ignore data))

(defun cmacs-clawtilla-fleet--known-rooms ()
  "Return every room the fleet buffer draws a row for.

Both the group rooms and each agent's direct room: the fleet lists
agents, and an agent's row is where its unread count appears."
  (let (rooms)
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (derived-mode-p 'cmacs-clawtilla-fleet-mode)
          (dolist (agent cmacs-clawtilla-fleet--agents)
            (when-let* ((room (alist-get 'dm_room agent)))
              (push room rooms)))
          (dolist (room cmacs-clawtilla-fleet--rooms)
            (when-let* ((id (alist-get 'id room)))
              (push id rooms))))))
    ;; The default, not this function again: `cmacs-clawtilla-known-rooms'
    ;; calls whatever the variable holds, and the variable holds this.
    (delete-dups
     (append rooms
             (let ((cmacs-clawtilla-known-rooms-function nil))
               (cmacs-clawtilla-known-rooms))))))

(setq cmacs-clawtilla-known-rooms-function
      #'cmacs-clawtilla-fleet--known-rooms)

(add-hook 'cmacs-clawtilla-event-hook #'cmacs-clawtilla-fleet--on-event)

(defun cmacs-clawtilla-fleet--redraw-all ()
  "Redraw every fleet buffer from what it already holds.

For a count or a mute that moved: nothing the daemon would be asked
has changed, only what is drawn beside it."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and (derived-mode-p 'cmacs-clawtilla-fleet-mode)
                 cmacs-clawtilla-connection)
        (cmacs-clawtilla-fleet--draw)))))

(add-hook 'cmacs-clawtilla-unread-changed-hook
          #'cmacs-clawtilla-fleet--redraw-all)


;; Mandatory for any single-key cmacs mode: without it Evil answers
;; first and the buffer is largely inert -- RET, `g', `n', TAB and
;; even `?' are Evil's in motion state.
(cmacs-clawtilla-setup-evil cmacs-clawtilla-fleet-mode-map 'cmacs-clawtilla-fleet-mode)

(provide 'cmacs-clawtilla-fleet)

;;; cmacs-clawtilla-fleet.el ends here
