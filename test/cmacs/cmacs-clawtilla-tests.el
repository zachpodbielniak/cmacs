;;; cmacs-clawtilla-tests.el --- Tests for the clawtilla client -*- lexical-binding: t; -*-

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

;; What can be tested without a daemon: the marshalling, the rules the
;; library answers, the rendering, and the source guards.
;;
;; The availability predicate checks a concrete DEFUN as well as the
;; flag.  The flag says the subsystem was compiled in; the DEFUN says
;; its symbols actually loaded -- and `cmacs-feature-p' is deliberately
;; not used, because it lives in cmacs.el, which is not loaded when a
;; test file is run on its own.  A void function there is a skip, and
;; every `skip-unless' in the file then passes vacuously while the suite
;; reports green having executed nothing.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)

(defun cmacs-clawtilla-tests--available-p ()
  "Non-nil when this build compiled in the clawtilla client."
  (and (boundp 'is-cmacs-clawtilla) is-cmacs-clawtilla
       (fboundp 'cmacs-clawtilla-supported-p)))

(declare-function cmacs-clawtilla-section--activity-turns
                  "cmacs-clawtilla-section")

(when (cmacs-clawtilla-tests--available-p)
  (require 'cmacs-clawtilla)
  (require 'cmacs-clawtilla-ui)
  (require 'cmacs-clawtilla-chat nil t))


;;;; The feature flag.

(ert-deftest cmacs-clawtilla-feature-flag ()
  "The feature flag is always bound, and agrees with the primitives."
  (should (boundp 'is-cmacs-clawtilla))
  (should (eq (and (boundp 'IS-CMACS-CLAWTILLA) IS-CMACS-CLAWTILLA)
              (and (boundp 'is-cmacs-clawtilla) is-cmacs-clawtilla)))
  (when (and (boundp 'is-cmacs-clawtilla) is-cmacs-clawtilla)
    (should (fboundp 'cmacs-clawtilla-supported-p))
    (should (cmacs-clawtilla-supported-p))))


;;;; Marshalling.

(ert-deftest cmacs-clawtilla-encode-takes-either-shape ()
  "A payload may be an alist or a plist.

Accepted in one place rather than at each call site, because a call
site that picks a representation per caller has to enumerate them and
that list is always one short -- which is exactly how a codex session
came to hand a plist to a TOML emitter expecting pairs."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((from-alist (cmacs-clawtilla--encode '((agent . "scout"))))
        (from-plist (cmacs-clawtilla--encode '(:agent "scout"))))
    (should (equal from-alist from-plist))
    (should (equal (cmacs-clawtilla--parse from-alist) '((agent . "scout")))))
  ;; nil is nil, not "{}": the daemon distinguishes a frame with no
  ;; payload from one carrying an empty object.
  (should (null (cmacs-clawtilla--encode nil))))

(ert-deftest cmacs-clawtilla-member-json-keeps-null-a-null ()
  "Cutting a member out of a reply must not turn null into an object.

This is a regression test for a bug that produced no visible symptom.
`json-parse-string' maps JSON null to nil and `json-serialize' writes
nil back as `{}', so re-encoding a parsed reply turned an agent whose
team is null -- which every agent in no team has -- into one whose team
is an OBJECT.  The team tally read that member and json-glib logged a
CRITICAL on every redraw, fatal under G_DEBUG=fatal-criticals, while the
counts on screen stayed correct because they came from the parsed copy."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let* ((raw "{\"agents\":[{\"id\":\"a\",\"team\":null},\
{\"id\":\"b\",\"team\":\"t\"}]}")
         (agents (cmacs-clawtilla-member-json raw 'agents)))
    (should (stringp agents))
    (should (string-match-p "\"team\":null" agents))
    (should-not (string-match-p "\"team\":{}" agents))
    ;; And an array stays an array.  A JSON array of objects parsed as a
    ;; list is a list of conses, which `json-serialize' cannot tell from
    ;; an alist -- it signals rather than guessing, inside a reply
    ;; callback where the signal is swallowed.
    (should (string-prefix-p "[" agents))))

(ert-deftest cmacs-clawtilla-get-walks-a-path ()
  "`cmacs-clawtilla-get' reaches nested members and tolerates absence."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((data (cmacs-clawtilla--parse "{\"hold\":{\"held\":true},\"n\":2}")))
    (should (eq t (cmacs-clawtilla-get data 'hold 'held)))
    (should (equal 2 (cmacs-clawtilla-get data 'n)))
    (should (null (cmacs-clawtilla-get data 'missing 'deeper)))))


;;;; The rules the library answers.

(ert-deftest cmacs-clawtilla-activity-label-comes-from-the-library ()
  "The activity sentence is the library's, including its absence.

Not assembled here: the CLI read `busy' and `peer' for as long as they
existed and rendered neither, and the web client drew a bare badge that
dropped `peer'.  A sentence written in three places is three
sentences."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (should (null (cmacs-clawtilla--activity-label nil nil)))
  (let ((working (cmacs-clawtilla--activity-label t nil))
        (with-peer (cmacs-clawtilla--activity-label t "scout")))
    (should (stringp working))
    (should (stringp with-peer))
    ;; The peer has to appear, which is the half the web client lost.
    (should (string-match-p "scout" with-peer))
    (should-not (equal working with-peer))))

(ert-deftest cmacs-clawtilla-run-boundaries-answer-two-questions ()
  "A run start and a new day are separate answers.

A new day always starts a run, but a run can start without the day
changing.  A client that collapsed them would either lose the day
divider or draw one on every message."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((first (cmacs-clawtilla--parse
                (cmacs-clawtilla--run-is-start nil nil "a" "2026-01-01")))
        (same (cmacs-clawtilla--parse
               (cmacs-clawtilla--run-is-start "a" "2026-01-01" "a"
                                              "2026-01-01")))
        (next-day (cmacs-clawtilla--parse
                   (cmacs-clawtilla--run-is-start "a" "2026-01-01" "a"
                                                  "2026-01-02"))))
    (should (eq t (alist-get 'start first)))
    (should (eq t (alist-get 'new-day first)))
    (should (null (alist-get 'start same)))
    (should (null (alist-get 'new-day same)))
    ;; Same sender, different day: a run starts and so does a day.
    (should (eq t (alist-get 'start next-day)))
    (should (eq t (alist-get 'new-day next-day)))))

(ert-deftest cmacs-clawtilla-alert-tiers-skip-the-noise ()
  "Which events are worth interrupting somebody for is the library's.

`turn.step' and `agent.typing' arrive constantly during a turn; a
client that alerted on them would train somebody to ignore the tier
that matters."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (should (equal "skip" (cmacs-clawtilla--alert-tier "turn.step" "a")))
  (should (equal "skip" (cmacs-clawtilla--alert-tier "agent.typing" "a")))
  (should (equal "error" (cmacs-clawtilla--alert-tier "message.refused" "a"))))

(ert-deftest cmacs-clawtilla-alert-on-screen-arrives-read ()
  "An alert that lands in front of somebody has been seen.

Marking it unread would leave a count that reading cannot clear."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (should (cmacs-clawtilla--alert-arrives-read t "error"))
  (should-not (cmacs-clawtilla--alert-arrives-read nil "error")))

(ert-deftest cmacs-clawtilla-unread-ignores-your-own-and-the-past ()
  "The unread rule is the library's, including its awkward clause.

Not your own room, not your own message, and not older than the
connection.  That last one is what stops connecting to a fleet marking
its whole history unread -- a count nothing can then clear."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((connected 1000)
        (rows (json-serialize ["room:a"])))
    ;; Somebody else, another room, after connecting, with a row: counts.
    (should (cmacs-clawtilla--unread-should-count
             "room:a" "room:b" "scout" 2000 connected rows))
    ;; The room being looked at: does not.
    (should-not (cmacs-clawtilla--unread-should-count
                 "room:a" "room:a" "scout" 2000 connected rows))
    ;; Older than the connection: does not.  This is the clause that
    ;; stops connecting to a fleet marking its whole history unread.
    (should-not (cmacs-clawtilla--unread-should-count
                 "room:a" "room:b" "scout" 10 connected rows))
    ;; Your own message: does not.
    (should-not (cmacs-clawtilla--unread-should-count
                 "room:a" "room:b" "user" 2000 connected rows))
    ;; A room this client has no row for: does not, because there is
    ;; nothing on screen a count could appear on.  Passing no rows at
    ;; all is the same answer, which is why omitting them made an
    ;; unread count impossible in the first cut of this primitive.
    (should-not (cmacs-clawtilla--unread-should-count
                 "room:z" "room:b" "scout" 2000 connected rows))
    (should-not (cmacs-clawtilla--unread-should-count
                 "room:a" "room:b" "scout" 2000 connected nil))))

(ert-deftest cmacs-clawtilla-team-tally-is-counted-once ()
  "The tally is the library's count, not one made from the rows drawn."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((tally (cmacs-clawtilla--parse
                (cmacs-clawtilla--team-tally
                 "[{\"id\":\"a\",\"team\":\"t\",\"state\":\"running\"},\
{\"id\":\"b\",\"team\":\"t\",\"state\":\"stopped\"},\
{\"id\":\"c\",\"team\":null,\"state\":\"running\"}]"
                 "t"))))
    (should (equal 2 (alist-get 'total tally)))
    (should (equal 1 (alist-get 'running tally)))))


;;;; Enumerations.

(ert-deftest cmacs-clawtilla-enumerations-are-walked ()
  "Every enumeration this client offers is asked for, and answers.

An empty answer would mean the client silently offering nothing to
choose from, which looks like a feature that does not exist."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (dolist (family '("section" "computer-type" "computer-view" "import-mode"
                    "measure-unit" "memory-scope" "appearance-scheme"
                    "appearance-theme" "relabel"))
    (let ((entries (cmacs-clawtilla-enum family)))
      (should entries)
      (dolist (entry entries)
        (should (stringp (alist-get 'nick entry)))
        (should (stringp (alist-get 'label entry)))))))

(ert-deftest cmacs-clawtilla-sections-carry-their-pages ()
  "A section carries its pages, and there is no flat page family.

clawtilla ships `clawt_page_count' without a `_nth' beside it and says
why: a page is reached through its section, never chosen from a list of
eleven.  Asking for a page family must answer nothing rather than
inventing one."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((sections (cmacs-clawtilla-enum "section")))
    (should (> (length sections) 1))
    (dolist (section sections)
      (should (alist-get 'pages section))
      (should (stringp (alist-get 'default-page section)))))
  (should (null (cmacs-clawtilla-enum "page"))))

(ert-deftest cmacs-clawtilla-computer-views-are-five-in-order ()
  "Shell, Screen, Mounts, Exchange and Browser, in the library's order.

Pinned because both graphical clients draw them in that order and a
third that disagreed would be a tab in one window and not another, with
nothing saying so.  Browser arrived with clawtilla 0.9.0, and the
computer buffer draws it rather than falling through to the shell."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (should (equal (cmacs-clawtilla-enum-nicks "computer-view")
                 '("shell" "screen" "mounts" "exchange" "browser"))))


;;;; Rendering.

(ert-deftest cmacs-clawtilla-markdown-renders-through-the-library ()
  "Markdown becomes faces, and text that looks like markup survives.

The parse is the library's cmark, so all three clients agree about what
markdown means.  The markup is parsed with libxml rather than by
regexp, because agents emit arbitrary text and a regexp that is nearly
right about nesting mangles somebody's message about HTML."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((rendered (cmacs-clawtilla-render-markdown "a **bold** word")))
    (should (string-match-p "bold" rendered))
    (should-not (string-match-p "<b>" rendered))
    (should (seq-some (lambda (i)
                        (let ((face (get-text-property i 'face rendered)))
                          (or (eq face 'bold)
                              (and (listp face) (memq 'bold face)))))
                      (number-sequence 0 (1- (length rendered))))))
  ;; Entities decode rather than leaking their escaped form.
  (let ((rendered (cmacs-clawtilla-render-markdown "a <tag> & more")))
    (should (string-match-p "<tag>" rendered))
    (should-not (string-match-p "&lt;" rendered))
    (should-not (string-match-p "&amp;" rendered))))

(ert-deftest cmacs-clawtilla-time-labels-come-from-the-library ()
  "One stamp and one format, across every client."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((now (truncate (float-time))))
    (should (stringp (cmacs-clawtilla--time-label now)))
    (should (stringp (cmacs-clawtilla--time-label now t)))))


;;;; Redrawing.

(ert-deftest cmacs-clawtilla-redraw-keeps-its-place ()
  "A redraw restores point by section identity, not by offset.

A fleet buffer redraws on every event, and the line an agent sits on
moves when a team above it gains a member.  Restoring a character
offset would land somewhere else and read as the buffer jumping on its
own -- most often while the fleet is busy, which is when somebody is
actually looking at it."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (with-temp-buffer
    (let ((draw (lambda (extra)
                  (cmacs-clawtilla-ui-preserving
                    (when extra
                      (cmacs-clawtilla-insert-section
                       :type 'agent :value "newcomer" :heading "newcomer"))
                    (cmacs-clawtilla-insert-section
                     :type 'agent :value "scout" :heading "scout")
                    (cmacs-clawtilla-insert-section
                     :type 'agent :value "scribe" :heading "scribe")))))
      (funcall draw nil)
      (goto-char (point-min))
      (search-forward "scribe")
      (goto-char (match-beginning 0))
      (should (equal "scribe" (cmacs-clawtilla-value-at-point 'agent)))
      ;; A row appears above it; point must still be on scribe.
      (funcall draw t)
      (should (equal "scribe" (cmacs-clawtilla-value-at-point 'agent))))))


(ert-deftest cmacs-clawtilla-a-child-section-outranks-its-parent ()
  "Point inside a nested section reports the innermost one.

A parent is written after its body, so applying its text property over
the whole range overwrites every section nested inside it.  In the
fleet buffer that meant point on an agent reported the TEAM it was in:
RET said there was nothing to open while sitting on the thing to open,
and nothing anywhere said why.

Nothing about the buffer looked wrong -- the agent was drawn, the
badges were right, the fold worked -- which is why this is a test and
not a thing to remember."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (with-temp-buffer
    (cmacs-clawtilla-insert-section
     :type 'team :value "research" :foldable t :heading "Research"
     :body (lambda ()
             (cmacs-clawtilla-insert-section
              :type 'agent :value '((id . "scout")) :level 1
              :heading "  scout")))
    (goto-char (point-min))
    (should (equal 'team (plist-get (cmacs-clawtilla-section-at-point) :type)))
    (search-forward "scout")
    (goto-char (match-beginning 0))
    (let ((section (cmacs-clawtilla-section-at-point)))
      (should (eq 'agent (plist-get section :type)))
      (should (equal "scout" (alist-get 'id (plist-get section :value)))))))

(ert-deftest cmacs-clawtilla-buffers-take-over-the-window ()
  "A clawtilla buffer takes the window rather than splitting it.

These buffers are the thing you are doing, not a reference you glance
at: a transcript in half a window is one nobody reads."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (should (eq cmacs-clawtilla-display-buffer-function
              #'pop-to-buffer-same-window))
  (save-window-excursion
    (delete-other-windows)
    (let ((before (length (window-list))))
      (cmacs-clawtilla-display (get-buffer-create "*clawtilla display test*"))
      (should (= before (length (window-list))))
      (should (equal "*clawtilla display test*" (buffer-name)))))
  (kill-buffer "*clawtilla display test*"))

(ert-deftest cmacs-clawtilla-saved-profiles-read-the-shared-file ()
  "Saved profiles come from clawtilla's file, not this session's links.

`cmacs-clawtilla--saved-connections' reads the connections file every
clawtilla client shares.  `cmacs-clawtilla--connections' is the list of
links THIS process has open.  The names are one word apart, and calling
the wrong one fails in the worst possible way: it answers an empty
list, which is exactly what somebody with no saved profiles would see.
It read as cmacs being unable to see machines the GTK client offers.

Asserted on the primitives rather than on the file's contents, because
a machine with no profiles saved must still pass -- what is being
pinned is which question gets asked."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  ;; The two answer different questions, and the saved one is a file.
  (should (stringp (cmacs-clawtilla--connections-path)))
  (let ((saved (cmacs-clawtilla--saved-connections))
        (open (cmacs-clawtilla--connections)))
    ;; Nothing is connected in a batch run, so the open list is empty
    ;; and any saved profile would be visible only through the other.
    (should (equal "[]" open))
    (when (and saved (not (equal saved "[]")))
      (should (cmacs-clawtilla-saved-profiles))
      (should (= (length (cmacs-clawtilla-saved-profiles))
                 (length (cmacs-clawtilla--parse saved))))
      (dolist (profile (cmacs-clawtilla-saved-profiles))
        (should (stringp (alist-get 'name profile)))
        ;; The description is the library's, and it is what hides the
        ;; token.  A profile that carried one into Lisp would be one
        ;; keystroke from a buffer.
        (should (stringp (alist-get 'describe profile)))
        (should-not (alist-get 'token profile))))))

(defconst cmacs-clawtilla-tests--modes
  '((cmacs-clawtilla-fleet-mode     . cmacs-clawtilla-fleet)
    (cmacs-clawtilla-agent-mode     . cmacs-clawtilla-agent)
    (cmacs-clawtilla-chat-mode      . cmacs-clawtilla-chat)
    (cmacs-clawtilla-computer-mode  . cmacs-clawtilla-computer)
    (cmacs-clawtilla-section-mode   . cmacs-clawtilla-section)
    (cmacs-clawtilla-settings-mode  . cmacs-clawtilla-settings)
    (cmacs-clawtilla-alerts-mode    . cmacs-clawtilla-alerts)
    (cmacs-clawtilla-teach-mode     . cmacs-clawtilla-teach)
    (cmacs-clawtilla-page-mode      . cmacs-clawtilla-page)
    (cmacs-clawtilla-pairing-mode   . cmacs-clawtilla-devices))
  "Every clawtilla major mode, and the feature that defines it.")

(ert-deftest cmacs-clawtilla-modes-own-their-shared-keys ()
  "Each mode map binds the shared keys itself rather than inheriting them.

This is what makes them work under Doom, and it is not obvious.
`cmacs-evil-setup-mode-map' promotes a map's OWN bindings and skips
inherited ones on purpose -- promoting what a `special-mode' keymap
inherits would put SPC, the Doom leader, above Evil.  So a shared
parent map means those keys are never promoted: under Evil TAB and the
section motions stay Evil's while the rest of the mode responds, which
is a buffer half of whose keys work and no error anywhere.

`g j' rather than a bare `g': see
`cmacs-clawtilla-tests--motion-keys' for why the prefix stays Evil's."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (dolist (entry cmacs-clawtilla-tests--modes)
    (require (cdr entry) nil t)
    (let ((map (symbol-value (intern (format "%s-map" (car entry))))))
      (dolist (key '("TAB" "C-j" "C-k" "g j" "g k" "g r" "q"))
        ;; Looked up with the parent detached: inheriting it is exactly
        ;; the failure being ruled out, so a plain lookup would pass.
        (let ((own (copy-keymap map)))
          (set-keymap-parent own nil)
          (should (lookup-key own (kbd key))))))))

(defconst cmacs-clawtilla-tests--motion-keys
  '("j" "k" "h" "l" "w" "b" "e" "W" "B" "E"
    "0" "$" "^" "G" "H" "M" "L" "{" "}" "(" ")" "%" "/"
    "n" "N" "f" "F" "t" "T" ";" "g"
    "C-u" "C-d" "C-f" "C-b" "C-e" "C-y" "C-o")
  "The keys an Evil user navigates with.

Not a list of every key Evil binds.  A clawtilla buffer is read-only,
so taking `d', `c', `x' or `i' costs nothing -- there is nothing to
delete, change or insert.  `evil-collection' says so itself: its
read-only setup remaps `i', `a', `o', `p', `d', `c', `x' and friends
to `ignore' in exactly these buffers.  Taking a MOTION costs the
buffer: `k' is how you move up, and a `k' that interrupts a turn
instead means somebody pressing it to scroll gets an error, or worse,
stops an agent.

`g' is in the list as a whole prefix.  A bare `g' takes `gg', `ge' and
every other `g' motion at once, so the rule is that `g' may be a prefix
keymap but never a command -- `gj'/`gk'/`gr' are fine and are what
`evil-collection-magit' uses.  `n' is here because it is
`evil-search-next': `evil-collection-magit' moves Magit's own `n'/`p'
off it for this reason, so a Doom user already expects section motion
on `C-j'/`C-k'.")

(defconst cmacs-clawtilla-tests--doom-leader-keys
  '("SPC" "," "M-SPC")
  "Doom's leader, localleader and alternate leader.

Taking one of these in an intercept map does not merely shadow a
motion, it removes the user's entire command tree inside the buffer.")

(ert-deftest cmacs-clawtilla-no-mode-steals-a-motion-key ()
  "No clawtilla buffer binds a key an Evil user needs to navigate.

These maps are Evil INTERCEPT maps, so whatever they bind wins
outright -- which is what makes them work under Doom and also what
makes this rule necessary.  Stealing an editing key in a read-only
buffer is free; stealing `k' is not.

Checked as a rule rather than remembered, because the list of commands
grows and each new one picks a letter."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((offenders nil))
    (dolist (entry cmacs-clawtilla-tests--modes)
      (require (cdr entry) nil t)
      (let* ((name (intern (format "%s-map" (car entry))))
             (map (and (boundp name) (symbol-value name))))
        (when map
          ;; The parent is detached: an inherited binding is not
          ;; promoted into the intercept map, so it does not shadow
          ;; Evil and is not this rule's business.
          (let ((own (copy-keymap map)))
            (set-keymap-parent own nil)
            (dolist (key (append cmacs-clawtilla-tests--motion-keys
                                 cmacs-clawtilla-tests--doom-leader-keys))
              ;; `commandp', not non-nil: `g' is deliberately a prefix
              ;; keymap holding `gj'/`gk'/`gr', and a prefix shadows
              ;; only the sequences it actually completes.
              (let ((def (lookup-key own (kbd key))))
                (when (commandp def)
                  (push (format "%s binds %s to %s" (car entry) key def)
                        offenders))))))))
    (should (null offenders))))

(ert-deftest cmacs-clawtilla-every-mode-registers-with-evil ()
  "Every clawtilla mode calls `cmacs-clawtilla-setup-evil'.

Checked in the source rather than by behaviour because Evil is not
loaded in a batch test run, and the failure being prevented is an
absent call: a mode that forgets it looks perfect in `emacs -Q' and is
inert under Doom, which is how this shipped the first time."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((dir (file-name-directory (locate-library "cmacs-clawtilla")))
        (missing nil))
    (dolist (entry cmacs-clawtilla-tests--modes)
      (let* ((feature (symbol-name (cdr entry)))
             (file (expand-file-name (concat feature ".el") dir)))
        (when (file-exists-p file)
          (with-temp-buffer
            (insert-file-contents file)
            (goto-char (point-min))
            (unless (search-forward
                     (format "(cmacs-clawtilla-setup-evil %s-map" (car entry))
                     nil t)
              (push (car entry) missing))))))
    (should (null missing))))

(ert-deftest cmacs-clawtilla-event-timestamps-are-microseconds ()
  "An event's stamp is in microseconds and is converted to seconds.

Everything that reads one -- the alert tier, the unread rule, every
label -- works in seconds, and feeding it microseconds does not fail.
It produces a date about fifty thousand years from now, which reads as
newer than everything and is wrong in no way anybody notices."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((event (cmacs-clawtilla--parse
                "{\"ts\":1789071308517850,\"subject\":\"dm:a:user\"}")))
    (should (= 1789071308 (cmacs-clawtilla-event-seconds event)))
    ;; A stamp already in seconds is left alone, so history loaded from
    ;; a different source is not divided twice.
    (should (= 1789071308
               (cmacs-clawtilla-event-seconds
                (cmacs-clawtilla--parse "{\"ts\":1789071308}"))))))

(ert-deftest cmacs-clawtilla-events-name-their-subject-and-detail ()
  "An event's room is `subject' and its payload is inside `detail'.

Not `room' and `sender', which is what the unread path read: both are
absent, so it found nothing and counted nothing -- silently, because a
count that stays at zero is what a quiet fleet looks like."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((event (cmacs-clawtilla--parse
                "{\"kind\":\"message\",\"subject\":\"dm:scout:user\",\
\"detail\":{\"from\":\"scout\",\"body\":\"hi\"}}")))
    (should (equal "dm:scout:user" (cmacs-clawtilla-event-subject event)))
    (should (equal "scout" (cmacs-clawtilla-event-detail event 'from)))
    (should (null (cmacs-clawtilla-get event 'room)))
    (should (null (cmacs-clawtilla-get event 'sender)))))

(ert-deftest cmacs-clawtilla-unread-rises-only-for-somebody-else ()
  "An agent's message raises a count; yours and the open room do not."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla-alerts--on-event)))
  (let* ((conn (cmacs-clawtilla--connection-create
                :handle 0 :name "t" :state 'connected :connected-at 1000))
         (cmacs-clawtilla-known-rooms-function (lambda () '("dm:scout:user")))
         (cmacs-clawtilla--viewing-room nil)
         (cmacs-clawtilla-unread (make-hash-table :test 'equal))
         (from-agent "{\"kind\":\"message\",\"subject\":\"dm:scout:user\",\
\"ts\":2000000000,\"detail\":{\"from\":\"scout\"}}")
         (from-you "{\"kind\":\"message\",\"subject\":\"dm:scout:user\",\
\"ts\":2000000000,\"detail\":{\"from\":\"user\"}}"))
    (cmacs-clawtilla-alerts--on-event conn "message"
                                      (cmacs-clawtilla--parse from-agent))
    (should (= 1 (cmacs-clawtilla-unread-count "dm:scout:user")))
    ;; Looking at it means reading it.
    (setq cmacs-clawtilla--viewing-room "dm:scout:user")
    (cmacs-clawtilla-alerts--on-event conn "message"
                                      (cmacs-clawtilla--parse from-agent))
    (should (= 1 (cmacs-clawtilla-unread-count "dm:scout:user")))
    ;; And your own message never counts.
    (setq cmacs-clawtilla--viewing-room nil)
    (cmacs-clawtilla-alerts--on-event conn "message"
                                      (cmacs-clawtilla--parse from-you))
    (should (= 1 (cmacs-clawtilla-unread-count "dm:scout:user")))))

(ert-deftest cmacs-clawtilla-steps-never-travel-re-encoded ()
  "A step goes back to C as the JSON that arrived, never re-encoded.

`json-parse-string' maps JSON false to nil and `json-serialize' writes
nil back as an empty object, so a step that has been through Lisp has
its `failed: false' turned into `{}'.  The library reads that member
with `json_object_get_boolean_member' behind a `has_member' check that
an object passes -- one GLib CRITICAL per step, per redraw, which is
why this arrived as a screenful of them on every tool call.

Asserted by splitting the RAW text and checking the result is sane:
under G_DEBUG=fatal-criticals a regression aborts, and without it the
counts still come out right, so this also pins the summary."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let* ((raw "[{\"step_kind\":\"tool\",\"tool\":\"read\",\"text\":\"a\",\
\"failed\":false,\"ts\":100000000},\
{\"step_kind\":\"tool\",\"tool\":\"edit\",\"text\":\"b\",\
\"failed\":false,\"ts\":900000000}]")
         ;; A message at 500 seconds overtakes the first step only: the
         ;; library divides a step stamp by a million before comparing,
         ;; because steps are microseconds and messages are seconds.
         (split (cmacs-clawtilla--parse
                 (cmacs-clawtilla--steps raw "scout" 500))))
    (should (= 1 (length (alist-get 'history split))))
    (should (= 1 (length (alist-get 'live split))))
    (should (equal "read" (alist-get 'tool (car (alist-get 'history split)))))
    (should (equal "edit" (alist-get 'tool (car (alist-get 'live split)))))
    ;; `failed' survives as a boolean rather than becoming an object.
    (should (memq (alist-get 'failed (car (alist-get 'history split)))
                  '(nil :false)))
    ;; And the summary is built in C, so nothing had to be re-encoded.
    (should (stringp (alist-get 'summary split)))
    (should-not (string-empty-p (alist-get 'summary split)))))

(defun cmacs-clawtilla-tests--steps-json (&rest stamps)
  "Return a raw steps array stamped at STAMPS microseconds."
  (json-serialize
   (vconcat (mapcar (lambda (ts)
                      `((step_kind . "tool") (tool . "read")
                        (text . "f") (failed . :false) (ts . ,ts)))
                    stamps))))

(ert-deftest cmacs-clawtilla-tool-calls-come-before-the-answer ()
  "A turn's tool calls sit above the message they produced.

They happened first.  Appending them after the message -- which is what
this did -- puts a turn's work below the answer it produced, so the
transcript reads backwards: you scroll past the reply to find out how
it was reached."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla-chat-mode)))
  (with-temp-buffer
    (cmacs-clawtilla-chat-mode)
    (setq-local cmacs-clawtilla-chat--agent "scout")
    (setq-local cmacs-clawtilla-chat--steps-json
                (cmacs-clawtilla-tests--steps-json 100000000 110000000))
    (cmacs-clawtilla-chat--append-messages
     (cmacs-clawtilla--parse
      "[{\"id\":\"m1\",\"sender\":\"user\",\"body\":\"ask\",\"ts\":90},
        {\"id\":\"m2\",\"sender\":\"scout\",\"body\":\"answer\",\"ts\":500}]"))
    (let ((text (buffer-string)))
      (should (string-match-p "read" text))
      ;; The run is between the question and the answer, not after it.
      (should (< (string-match "ask" text) (string-match "read" text)))
      (should (< (string-match "read" text) (string-match "answer" text))))))

(ert-deftest cmacs-clawtilla-tool-runs-fold ()
  "A run of tool calls starts collapsed and TAB opens it.

Collapsed because a turn can be twenty calls long and what somebody
reads is the answer.  Folded with an overlay rather than by redrawing:
this transcript appends and is never rebuilt, so there is nothing to
re-render a fold into."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla-chat-toggle-step-run)))
  (with-temp-buffer
    (cmacs-clawtilla-chat-mode)
    (setq-local cmacs-clawtilla-chat--agent "scout")
    (setq-local cmacs-clawtilla-chat--steps-json
                (cmacs-clawtilla-tests--steps-json 100000000 110000000))
    (cmacs-clawtilla-chat--append-messages
     (cmacs-clawtilla--parse
      "[{\"id\":\"m2\",\"sender\":\"scout\",\"body\":\"answer\",\"ts\":500}]"))
    (let ((body (seq-find (lambda (o)
                            (overlay-get o 'cmacs-clawtilla-step-body))
                          (overlays-in (point-min) (point-max)))))
      (should body)
      (should (overlay-get body 'invisible))
      ;; The heading is what carries the toggle, and it is visible.
      (goto-char (point-min))
      (should (re-search-forward "\u25b8" nil t))
      (goto-char (match-beginning 0))
      (cmacs-clawtilla-chat-toggle-step-run)
      (should-not (overlay-get body 'invisible))
      ;; And the marker follows the state, so the buffer does not lie.
      (goto-char (point-min))
      (should (re-search-forward "\u25be" nil t)))))

(ert-deftest cmacs-clawtilla-composing-is-a-buffer ()
  "A message is written in a buffer, with C-c C-c and C-c C-k.

The minibuffer can hold a paragraph and is a bad place to write one:
no newline without a prefix, no wrapping, and nothing you can leave and
come back to."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla-chat-compose)))
  (let (compose)
    (unwind-protect
        (with-temp-buffer
          (cmacs-clawtilla-chat-mode)
          (setq-local cmacs-clawtilla-chat--agent "scout")
          (setq compose (cmacs-clawtilla-chat-compose "one\ntwo"))
          (with-current-buffer compose
            (should (derived-mode-p 'cmacs-clawtilla-chat-compose-mode))
            (should (eq (key-binding (kbd "C-c C-c"))
                        'cmacs-clawtilla-chat-compose-send))
            (should (eq (key-binding (kbd "C-c C-k"))
                        'cmacs-clawtilla-chat-compose-cancel))
            ;; Multiple lines survive, which is the point of it.
            (should (equal "one\ntwo" (buffer-string)))))
      (when (buffer-live-p compose) (kill-buffer compose)))))

;;;; Source guards.

(ert-deftest cmacs-clawtilla-answers-every-gtk-slash-command ()
  "The twenty-one slash commands the GTK client answers are answered here.

Checked as a list rather than by behaviour because the failure being
prevented is a missing entry, not a broken one: a command nobody
implemented is invisible until somebody types it."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (boundp 'cmacs-clawtilla-chat-slash-commands)))
  (dolist (command '("/agents" "/attach" "/clear" "/compose" "/copy" "/edit"
                     "/export" "/files" "/flow" "/help" "/interrupt"
                     "/memory" "/new" "/recall" "/reset" "/restart" "/retry"
                     "/session" "/start" "/stop" "/tasks"))
    (should (assoc command cmacs-clawtilla-chat-slash-commands)))
  (should (= 21 (length cmacs-clawtilla-chat-slash-commands))))

(ert-deftest cmacs-clawtilla-holds-no-copy-of-an-enumeration ()
  "No value the library enumerates is spelled out in the elisp.

Having a copy of the list is what makes a client able to disagree with
it.  This is the same rule clawtilla's `make parity' enforces, checked
here too so it fails in the suite a developer already runs."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((sources (directory-files
                  (file-name-directory (locate-library "cmacs-clawtilla"))
                  t "\\`cmacs-clawtilla.*\\.el\\'"))
        (offenders nil))
    (dolist (family '("appearance-theme" "appearance-scheme"))
      (dolist (nick (cmacs-clawtilla-enum-nicks family))
        ;; Short nicks are excluded: a two-letter value is evidence of
        ;; nothing, and a check that reports a hardcoding which is not
        ;; there is one people learn to ignore.
        (when (> (length nick) 4)
          (dolist (file sources)
            (with-temp-buffer
              (insert-file-contents file)
              (goto-char (point-min))
              (when (search-forward (format "\"%s\"" nick) nil t)
                (push (cons nick (file-name-nondirectory file))
                      offenders)))))))
    (should (null offenders))))

(ert-deftest cmacs-clawtilla-unfiled-agents-come-first ()
  "Agents in no team are drawn above the teams, and the option flips it.

They are the rows with no lead to answer for them, and they used to sit
after every team -- which on a fleet of any size is below the fold.
Checked by rendering, not by reading the option: the ordering lives in
the draw function, so an option nothing consults would pass a test that
only asked what the option was set to."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-fleet nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-fleet--draw))
  (cl-flet
      ((order
         (first)
         (with-temp-buffer
           (cmacs-clawtilla-fleet-mode)
           (setq-local cmacs-clawtilla-fleet-no-team-first first)
           (setq-local cmacs-clawtilla-connection
                       (cmacs-clawtilla--connection-create
                        :name "test" :state 'connected))
           (setq-local cmacs-clawtilla-fleet--teams
                       '(((id . "forge") (name . "forge"))))
           (setq-local cmacs-clawtilla-fleet--agents
                       '(((id . "ox") (name . "ox") (team . "forge")
                          (state . "running"))
                         ((id . "jackal") (name . "jackal")
                          (state . "running"))))
           (let ((inhibit-read-only t))
             (cmacs-clawtilla-fleet--draw))
           (let ((text (buffer-string)))
             (cons (string-match "No team" text)
                   (string-match "forge" text))))))
    (let ((on (order t))
          (off (order nil)))
      ;; Both groups must actually be on screen either way, or "first"
      ;; would be satisfied by having dropped the other one.
      (should (car on)) (should (cdr on))
      (should (car off)) (should (cdr off))
      (should (< (car on) (cdr on)))
      (should (> (car off) (cdr off)))))
  ;; And the DEFAULT is unfiled-first, which is the part that was
  ;; actually asked for.  Read from `standard-value' rather than the
  ;; variable, so a developer who has customised it does not silently
  ;; pass a test about what ships.
  (should (eval (car (get 'cmacs-clawtilla-fleet-no-team-first
                          'standard-value))
                t)))

;;;; Activity, Fleet, Browser, accounts and policy (clawtilla 0.2-0.9).

(ert-deftest cmacs-clawtilla-gtype-enum-families-are-walked ()
  "Browser modes, policy modes and action classes come off their GTypes.

libclawt registers these three only as GTypes, with no label table, so
the label is the nick made readable -- and the daemon validates
`agent.set' against the same GType, so what is offered is what saving
accepts."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--enum)
                    (cmacs-clawtilla-enum "browser-mode")))
  (dolist (family '("browser-mode" "policy-mode" "action-class"
                    "usage-period" "decision-state"))
    (let ((entries (cmacs-clawtilla-enum family)))
      (should entries)
      (dolist (entry entries)
        (should (stringp (alist-get 'nick entry)))
        (should (stringp (alist-get 'label entry)))
        ;; Humanised: no separator survives, and it starts upper-case.
        (should-not (string-match-p "[_-]" (alist-get 'label entry)))
        (should (let ((case-fold-search nil))
                  (string-match-p "\\`[[:upper:][:digit:]]"
                                  (alist-get 'label entry)))))))
  ;; A policy mode with an underscore keeps it in the nick -- that is
  ;; what `policy.rules' must spell -- and only the label loses it.
  (should (seq-some (lambda (nick) (string-match-p "_" nick))
                    (cmacs-clawtilla-enum-nicks "policy-mode")))
  ;; Exactly one period is the library's default.
  (should (= 1 (length (seq-filter (lambda (p) (eq t (alist-get 'default p)))
                                   (cmacs-clawtilla-enum "usage-period")))))
  ;; Decision states carry the integer `decision.list' sends.
  (dolist (entry (cmacs-clawtilla-enum "decision-state"))
    (should (integerp (alist-get 'value entry)))))

(ert-deftest cmacs-clawtilla-grok-job-states-are-the-librarys ()
  "Grok job states come from libclawt: nick, label, tone and attention."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((states (cmacs-clawtilla-enum "grok-job-state")))
    (should (>= (length states) 8))
    (dolist (s states)
      (should (stringp (alist-get 'nick s)))
      (should (stringp (alist-get 'label s)))
      (should (member (alist-get 'tone s) '("good" "bad" "warn" "info" "neutral")))
      (should (memq (alist-get 'attention s) '(t nil))))
    ;; The badge count is the library's rule: a failed job needs somebody,
    ;; a finished one does not.
    (should (eq t (alist-get 'attention
                             (seq-find (lambda (s) (equal (alist-get 'nick s) "failed"))
                                       states))))
    (should-not (alist-get 'attention
                           (seq-find (lambda (s) (equal (alist-get 'nick s) "done"))
                                     states)))))

(ert-deftest cmacs-clawtilla-grok-page-draws ()
  "The Grok page draws reachability, bots, jobs and the bot's own text."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (require 'cmacs-clawtilla-section nil t)))
  (with-temp-buffer
    (cmacs-clawtilla-section-mode)
    (setq-local cmacs-clawtilla-section--page "grok")
    (setq-local cmacs-clawtilla-section--reply
                `((bots . ((reachable . nil)
                           (unreachable_reason . "tailscale is not up")
                           (bots . (((name . "scout") (description . "x")
                                     (agents . ("ada" "bob"))
                                     (key_configured . t) (mcp_key . nil))))))
                  (jobs . ((attention . 1)
                           (jobs . (((id . "gj-1") (bot . "scout") (agent . "ada")
                                     (state . "failed") (instructions . "find it")
                                     (created_at . 0)
                                     (note . "<b>could not</b>"))))))))
    (let ((inhibit-read-only t))
      (cmacs-clawtilla-grok-draw))
    (let ((text (buffer-string)))
      (should (string-match-p "No job can be sent right now: tailscale is not up" text))
      (should (string-match-p "scout" text))
      (should (string-match-p "reachable by ada, bob" text))
      (should (string-match-p "HTTP only" text))
      (should (string-match-p "1 need you" text))
      (should (string-match-p "gj-1 for ada" text))
      ;; The bot's text is drawn as text.
      (should (string-match-p "<b>could not</b>" text)))))

(ert-deftest cmacs-clawtilla-trigger-update-types-values ()
  "trigger.update sends integers and booleans as JSON, not strings."
  (skip-unless (require 'cmacs-clawtilla-section nil t))
  (let (sent)
    (cl-letf (((symbol-function 'cmacs-clawtilla-section--row-id) (lambda () "t1"))
              ((symbol-function 'cmacs-clawtilla-section--send)
               (lambda (_kind payload) (setq sent payload))))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "organization_id"))
                ((symbol-function 'read-string) (lambda (&rest _) "42")))
        (cmacs-clawtilla-section-trigger-update))
      (should (equal (alist-get 'organization_id sent) 42))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "ignore_actors"))
                ((symbol-function 'read-string) (lambda (&rest _) "bot1,bot2")))
        (cmacs-clawtilla-section-trigger-update))
      (should (equal (alist-get 'ignore_actors sent) "bot1,bot2"))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "enabled"))
                ((symbol-function 'read-string) (lambda (&rest _) "false")))
        (cmacs-clawtilla-section-trigger-update))
      (should (eq (alist-get 'enabled sent) :false)))))

(ert-deftest cmacs-clawtilla-sparkline-is-the-librarys ()
  "One character per day, a gap for a day that cost nothing."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--sparkline)))
  (let ((strip (cmacs-clawtilla--sparkline '(0 10 20 0 40))))
    (should (= 5 (length strip)))
    ;; An idle day is drawn unlike the smallest spend.
    (should-not (eq (aref strip 0) (aref strip 1)))
    (should (eq (aref strip 0) (aref strip 3)))
    ;; The largest is the tallest, so it differs from a smaller one.
    (should-not (eq (aref strip 4) (aref strip 1))))
  (should (equal "" (cmacs-clawtilla--sparkline nil))))

(ert-deftest cmacs-clawtilla-activity-words-are-the-librarys ()
  "A turn's age and the Stop question are libclawt's sentences."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--activity-elapsed)))
  (let* ((now 1800000000000000)
         (short (cmacs-clawtilla--activity-elapsed (- now 45000000) now))
         (long (cmacs-clawtilla--activity-elapsed (- now 3900000000) now))
         (future (cmacs-clawtilla--activity-elapsed (+ now 5000000) now)))
    (should (stringp short))
    (should-not (equal short long))
    ;; A turn stamped in the future by a skewed clock is not negative.
    (should-not (string-match-p "-" future)))
  (let ((prompt (cmacs-clawtilla--activity-stop-prompt "scout" 3)))
    (should (stringp prompt))
    (should (string-match-p "scout" prompt))))

(defconst cmacs-clawtilla-tests--usage-reply
  (concat "{\"since\":0,\"now\":1800000000,"
          "\"daily_fleet_budget_micros\":5000000,"
          "\"days\":[" (mapconcat (lambda (n) (format "{\"start\":%d,\"cost_micros\":%d}"
                                                      n (* n 1000)))
                                  (number-sequence 1 14) ",")
          "],"
          "\"total\":{\"turns\":3,\"cost_micros\":3000000},"
          "\"agents\":[{\"id\":\"scout\",\"name\":\"Scout\",\"turns\":2,"
          "\"cost_micros\":2000000,\"last_turn_at\":1799990000,"
          "\"idle\":\"idle\",\"idle_tone\":\"warn\",\"state\":\"running\","
          "\"asleep\":false,\"idle_stop_hours\":0,\"daily\":["
          (mapconcat #'number-to-string
                     '(0 0 0 0 0 0 0 0 0 0 0 0 1000000 1000000) ",")
          "]},{\"id\":\"ox\",\"name\":\"Ox\",\"turns\":1,"
          "\"cost_micros\":1000000,\"last_turn_at\":0,\"idle\":\"never used\","
          "\"idle_tone\":\"neutral\",\"state\":\"stopped\",\"asleep\":false,"
          "\"daily\":[]}]}")
  "A `usage.summary' reply in the 0.8.0 shape, as the daemon sends it.")

(ert-deftest cmacs-clawtilla-fleet-view-answers-the-page ()
  "The Fleet page's figures and wording all come out of one library call."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--fleet-view)))
  (let* ((view (cmacs-clawtilla--parse
                (cmacs-clawtilla--fleet-view cmacs-clawtilla-tests--usage-reply)))
         (agents (alist-get 'agents view)))
    (should (stringp (alist-get 'summary view)))
    (should (stringp (alist-get 'strip view)))
    (should (= 2 (length agents)))
    (should (equal "scout" (alist-get 'id (car agents))))
    ;; A per-agent strip is one cell per daily figure.
    (should (= 14 (length (alist-get 'strip (car agents)))))
    (should (equal "" (alist-get 'strip (cadr agents))))
    (should (stringp (alist-get 'cost (car agents))))
    (should (stringp (alist-get 'share (car agents)))))
  ;; The model the page draws zips the daemon's rows with the view's.
  (require 'cmacs-clawtilla-section nil t)
  (when (fboundp 'cmacs-clawtilla-section--fleet-merge)
    (let* ((model (cmacs-clawtilla-section--fleet-merge
                   cmacs-clawtilla-tests--usage-reply))
           (first (car (alist-get 'agents model))))
      (should (equal "Scout" (alist-get 'name first)))
      (should (equal "scout" (alist-get 'id (alist-get 'view first)))))))

(ert-deftest cmacs-clawtilla-fleet-payload-is-the-librarys ()
  "The Fleet request is built by libclawt: days, and sorted by cost."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--fleet-payload)))
  (let ((payload (cmacs-clawtilla--parse (cmacs-clawtilla--fleet-payload nil 14))))
    (should (equal 14 (alist-get 'days payload)))
    (should (equal "cost" (alist-get 'sort payload)))
    (should (integerp (alist-get 'since payload))))
  (should (stringp (cmacs-clawtilla--format-cost 1500000))))

(ert-deftest cmacs-clawtilla-browser-line-has-a-sentence-for-nothing ()
  "No session is a sentence of its own, not an empty line."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--browser-line)))
  (should (> (length (cmacs-clawtilla--browser-line nil)) 0))
  (should (> (length (cmacs-clawtilla--browser-line
                      "{\"key\":\"agent:a\",\"running\":false}"))
             0)))

(ert-deftest cmacs-clawtilla-browser-click-maps-to-page-pixels ()
  "A click on the scaled picture lands on the page's own CSS pixel."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-computer nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-computer--map-click))
  ;; Drawn at half size: double back up.
  (should (equal '(200 100) (let ((p (cmacs-clawtilla-computer--map-click
                                      100 50 '(640 . 400) '(1280 . 800))))
                              (list (car p) (cdr p)))))
  ;; Unscaled is the identity.
  (should (equal '(7 . 9) (cmacs-clawtilla-computer--map-click
                           7 9 '(100 . 100) '(100 . 100))))
  ;; The edge is clamped inside the page.
  (should (equal '(99 . 99) (cmacs-clawtilla-computer--map-click
                             500 500 '(100 . 100) '(100 . 100))))
  (should-not (cmacs-clawtilla-computer--map-click 1 1 nil '(10 . 10)))
  ;; The page's size is read from the PNG's own header.
  (let ((png (concat "\x89PNG\r\n\x1a\n" "\0\0\0\rIHDR"
                     (unibyte-string 0 0 5 0 0 0 3 32)
                     (make-string 8 0))))
    (should (equal '(1280 . 800) (cmacs-clawtilla-computer--png-size png))))
  (should-not (cmacs-clawtilla-computer--png-size "not a picture")))

(ert-deftest cmacs-clawtilla-routine-flags-are-json-booleans ()
  "Routine flags travel as true and false, never as nil or a string.

nil serializes as an empty object; a string that is not a boolean reads
as the default.  Either way the request succeeds and does the other
thing."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-section nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-section--routine-payload))
  (let* ((payload (cmacs-clawtilla-section--routine-payload
                   "nightly" '(("model" . "haiku") ("read_only" . t)
                               ("proactive" . nil) ("locked" . :false))))
         (json (cmacs-clawtilla--encode payload)))
    (should (equal "nightly" (alist-get 'id payload)))
    (should (equal "haiku" (alist-get 'model payload)))
    (should (eq t (alist-get 'read_only payload)))
    (should (eq :false (alist-get 'proactive payload)))
    (should (eq :false (alist-get 'locked payload)))
    (should (string-match-p "\"proactive\":false" json))
    (should-not (string-match-p "{}" json))))

(ert-deftest cmacs-clawtilla-decisions-are-named-by-decision ()
  "Answer, dismiss and delete name the decision as `decision', not `id'.

The daemon reads `decision' (daemon-misc.c); with `id' every answer was
refused and none ever reached the agent that asked."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-section nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-section-delete-decision))
  (let ((sent nil))
    (cl-letf (((symbol-function 'cmacs-clawtilla-section--send)
               (lambda (kind payload) (push (cons kind payload) sent)))
              ((symbol-function 'cmacs-clawtilla-section--row-id)
               (lambda () "d-1"))
              ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (with-temp-buffer
        (setq-local cmacs-clawtilla-section--page "decisions")
        (cmacs-clawtilla-section-answer "approve")
        (cmacs-clawtilla-section-dismiss)
        (cmacs-clawtilla-section-delete-decision)))
    (should (= 3 (length sent)))
    (dolist (entry sent)
      (should (equal "d-1" (alist-get 'decision (cdr entry))))
      (should-not (assq 'id (cdr entry))))
    (should (assoc "decision.delete" sent))))

(ert-deftest cmacs-clawtilla-agent-set-sends-key-and-value ()
  "`agent.set' takes KEY and VALUE as strings, booleans spelled out."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-agent nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-agent--set-payload))
  (should (equal '((agent . "scout") (key . "runtime.autostart")
                   (value . "true"))
                 (cmacs-clawtilla-agent--set-payload
                  "scout" (cmacs-clawtilla-agent--setting-key 'autostart) "yes")))
  (should (equal "false" (alist-get 'value (cmacs-clawtilla-agent--set-payload
                                            "a" "enabled" :false))))
  (should (equal "model.model" (cmacs-clawtilla-agent--setting-key 'model)))
  ;; A field drawn from `settings' is already its own key.
  (should (equal "model.account"
                 (cmacs-clawtilla-agent--setting-key 'model.account)))
  (should (equal "" (alist-get 'value (cmacs-clawtilla-agent--set-payload
                                       "a" "computer.use" nil)))))

(ert-deftest cmacs-clawtilla-policy-rules-keep-their-order ()
  "Changing a rule replaces it where it stands; the first match decides."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-agent nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-agent--policy-put))
  (let ((rules (cmacs-clawtilla-agent--policy-split
                "exec=review, write=allow,, external=ask ")))
    (should (equal '("exec=review" "write=allow" "external=ask") rules))
    (should (equal '("exec=deny" "write=allow" "external=ask")
                   (cmacs-clawtilla-agent--policy-put rules "exec" "deny")))
    (should (equal '("exec=review" "write=allow" "external=ask" "Bash=ask")
                   (cmacs-clawtilla-agent--policy-put rules "Bash" "ask")))
    (should (equal "exec=review, write=allow, external=ask"
                   (cmacs-clawtilla-agent--policy-join rules))))
  (should (null (cmacs-clawtilla-agent--policy-split ""))))

(ert-deftest cmacs-clawtilla-account-picker-shows-why-not ()
  "Unusable accounts are shown with the daemon's reason, and marked."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-agent nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-agent--account-choices))
  (let ((choices (cmacs-clawtilla-agent--account-choices
                  '(((id . "work") (usable . t) (description . "the job"))
                    ((id . "home") (usable) (reason . "codex cannot take it"))))))
    (should (= 3 (length choices)))
    ;; The CLI's own login comes first and names no account.
    (should (null (nth 1 (car choices))))
    (should (equal "work" (nth 1 (nth 1 choices))))
    (should (null (nth 2 (nth 1 choices))))
    (should (equal "codex cannot take it" (nth 2 (nth 2 choices))))
    (should (string-match-p "codex cannot take it" (car (nth 2 choices))))))

(ert-deftest cmacs-clawtilla-shared-computers-leave-out-the-host ()
  "A host computer is not shareable; who uses each machine is shown."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-agent nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-agent--shared-choices))
  (let ((choices (cmacs-clawtilla-agent--shared-choices
                  '(((id . "lab") (type . "container") (shareable . t)
                     (state . "running") (users "a" "b") (running "a"))
                    ((id . "me") (type . "host") (shareable)
                     (state . "unbuilt") (users) (running))))))
    (should (= 2 (length choices)))
    (should (null (cdr (car choices))))
    (should (equal "lab" (cdr (nth 1 choices))))
    (should (string-match-p "2 users, 1 running" (car (nth 1 choices))))))

(ert-deftest cmacs-clawtilla-activity-turns-carry-a-summary ()
  "Each turn gets a stable id and its steps summed by the library."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--step-summary)))
  (require 'cmacs-clawtilla-section nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-section--activity-turns))
  (let* ((json (concat
                "{\"now\":1800000000000000,\"turns\":[{\"agent\":\"scout\","
                "\"room\":\"dm:scout\",\"started\":1799999990000000,"
                "\"steerable\":true,\"running_turns\":1,\"step_count\":1,"
                "\"steps\":[{\"kind\":\"tool\",\"tool\":\"Read\","
                "\"text\":\"a.c\",\"failed\":null,\"ts\":1799999995}]}]}"))
         (turns (cmacs-clawtilla-section--activity-turns json)))
    (should (= 1 (length turns)))
    (should (equal "scout/dm:scout" (alist-get 'id (car turns))))
    (should (eq t (alist-get 'steerable (car turns))))
    (should (assq 'summary (car turns)))))


;;;; clawtilla 0.82 and 0.83: sessions, forks, reactions, emoji,
;;;; rehearsals, Why?, best-of and the VNC viewer.

(defmacro cmacs-clawtilla-tests--capturing (var &rest body)
  "Run BODY with every `cmacs-clawtilla-request' pushed onto VAR, unsent.

Each entry is (KIND . PAYLOAD), the frame as it would have gone to the
daemon; the callback is never called."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'cmacs-clawtilla-request)
              (lambda (_conn kind &optional payload _callback)
                (push (cons kind payload) ,var)
                nil))
             ((symbol-function 'cmacs-clawtilla-current)
              (lambda () 'test-connection)))
     ,@body))

(ert-deftest cmacs-clawtilla-session-slash-command-sends-the-frames ()
  "`/session' opens, renames, archives and resets as the daemon names them.

A session is named by its agent and its sid; a new one by its agent
and an optional name."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (skip-unless (fboundp 'cmacs-clawtilla-chat-session))
  (let ((sent nil))
    (cmacs-clawtilla-tests--capturing sent
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (with-temp-buffer
          (cmacs-clawtilla-chat-mode)
          (setq-local cmacs-clawtilla-chat--agent "scout")
          (setq-local cmacs-clawtilla-chat--room "dm:user:scout")
          (cmacs-clawtilla-chat--slash "/session new Research")
          (should (equal "Research"
                         (alist-get 'name (alist-get "session.new" sent
                                                     nil nil #'equal))))
          (should (equal "scout" (alist-get 'agent (alist-get "session.new" sent
                                                              nil nil #'equal))))
          ;; Acting on a session needs one on screen.
          (should-error (cmacs-clawtilla-chat--slash "/session rename x")
                        :type 'user-error)
          (setq-local cmacs-clawtilla-chat--session
                      '((sid . "s1") (name . "Research")
                        (room . "session:scout:s1")))
          (setq-local cmacs-clawtilla-chat--room "session:scout:s1")
          (cmacs-clawtilla-chat--slash "/session rename Deep dive")
          (cmacs-clawtilla-chat--slash "/session archive")
          (cmacs-clawtilla-chat--slash "/reset")
          (dolist (kind '("session.rename" "session.archive" "session.reset"))
            (let ((payload (alist-get kind sent nil nil #'equal)))
              (should payload)
              (should (equal "scout" (alist-get 'agent payload)))
              (should (equal "s1" (alist-get 'sid payload)))))
          (should (equal "Deep dive"
                         (alist-get 'name (alist-get "session.rename" sent
                                                     nil nil #'equal))))
          ;; `/reset' in a session drops that session, never the agent.
          (should-not (assoc "agent.reset" sent))
          ;; And what is typed there goes to the session's own room.
          (should (equal "session:scout:s1" (cmacs-clawtilla-chat--target))))))))

(ert-deftest cmacs-clawtilla-session-activity-reads-like-a-switcher ()
  "A session row says its name, its unread count and how long ago."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (skip-unless (fboundp 'cmacs-clawtilla-chat--session-activity))
  (should (equal "Research" (cmacs-clawtilla-chat--session-activity
                             '((name . "Research") (unread . 0)))))
  (should (string-prefix-p "Research (3)"
                           (cmacs-clawtilla-chat--session-activity
                            '((name . "Research") (unread . 3)
                              (last_ts . 1700000000))))))

(ert-deftest cmacs-clawtilla-session-lineage-is-the-librarys ()
  "Where a fork came from is libclawt's sentence; nobody's fork has none."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--ask)))
  (should-not (cmacs-clawtilla-ask
               "session-lineage"
               :session (cons :json "{\"sid\":\"s1\",\"forked_from\":null}")))
  (let ((label (cmacs-clawtilla-ask
                "session-lineage"
                :session (cons :json (concat
                                      "{\"sid\":\"s2\",\"forked_from\":"
                                      "{\"room\":\"dm:user:scout\","
                                      "\"message\":\"m1\",\"ts\":1700000000,"
                                      "\"name\":\"Main\",\"mode\":\"replay\"}}")))))
    (should (stringp label))
    (should (string-match-p "Main" label))))

(ert-deftest cmacs-clawtilla-fork-names-the-room-and-the-message ()
  "Fork from here sends `session.fork' with the room and the message id."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (skip-unless (fboundp 'cmacs-clawtilla-chat-fork))
  (let ((sent nil))
    (cl-letf (((symbol-function 'cmacs-clawtilla-request-both)
               (lambda (_conn kind &optional payload _callback)
                 (push (cons kind payload) sent)))
              ((symbol-function 'cmacs-clawtilla-current)
               (lambda () 'test-connection))
              ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (with-temp-buffer
        (cmacs-clawtilla-chat-mode)
        (setq-local cmacs-clawtilla-chat--agent "scout")
        (setq-local cmacs-clawtilla-chat--room "dm:user:scout")
        (let ((inhibit-read-only t))
          (insert (propertize "hello\n" 'cmacs-clawtilla-section
                              '(:type message :value ((id . "m7")
                                                      (body . "hello"))))))
        (goto-char (point-min))
        (cmacs-clawtilla-chat-fork)))
    (should (equal '(("session.fork" (room . "dm:user:scout")
                      (message_id . "m7")))
                   sent))))

(ert-deftest cmacs-clawtilla-reactions-draw-and-send ()
  "A message's reactions are chips from the library; a chip sends a frame.

Grouped by emoji in the order each was first put on, counted, and the
operator's own marked -- clicking that one takes it back."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--ask)
                    (fboundp 'cmacs-clawtilla-chat--insert-reactions)))
  (let* ((reactions (list '((from . "user") (emoji . "👍") (ts . 1700000000))
                          '((from . "scout") (emoji . "👍") (ts . 1700000001))
                          '((from . "scout") (emoji . "🎉") (ts . 1700000002))))
         (view (cmacs-clawtilla-ask-parsed "reactions"
                                           :reactions (vconcat reactions)))
         (chips (alist-get 'chips view))
         (sent nil))
    (should (= 2 (length chips)))
    (should (equal 2 (alist-get 'count (car chips))))
    (should (eq t (alist-get 'mine (car chips))))
    (should-not (alist-get 'mine (cadr chips)))
    (should (stringp (alist-get 'summary view)))
    (should-not (cmacs-clawtilla-ask "reactions" :reactions []))
    (cmacs-clawtilla-tests--capturing sent
      (with-temp-buffer
        (setq-local cmacs-clawtilla-chat--room "dm:user:scout")
        (cmacs-clawtilla-chat--insert-reactions
         `((id . "m7") (reactions . ,reactions)))
        (should (string-match-p "👍 2" (buffer-string)))
        (goto-char (point-min))
        (search-forward "👍")
        ;; Mine: the chip takes it back.
        (push-button (1- (point)))))
    (should (equal '(("message.unreact" (room . "dm:user:scout")
                      (message . "m7") (emoji . "👍")))
                   sent))))

(ert-deftest cmacs-clawtilla-emoji-shortcodes-are-the-librarys ()
  "`:shortcode' completion opens on libclawt's rule and expands on send."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--ask)))
  (let ((answer (cmacs-clawtilla-ask-parsed "emoji-complete" :text "nice :thu")))
    (should (equal "thu" (alist-get 'prefix answer)))
    (should (equal 5 (alist-get 'start answer)))
    (should (seq-find (lambda (c) (equal "👍" (alist-get 'glyph c)))
                      (alist-get 'candidates answer))))
  ;; A time and an address never open it.
  (should-not (cmacs-clawtilla-ask "emoji-complete" :text "at 12:30"))
  (should-not (cmacs-clawtilla-ask "emoji-complete" :text "http://x"))
  (should (equal "ship it 👍"
                 (cmacs-clawtilla-ask "emoji-expand" :text "ship it :+1:")))
  ;; A code span is left as typed.
  (should (equal "`:+1:`" (cmacs-clawtilla-ask "emoji-expand" :text "`:+1:`")))
  (should (equal "👍" (cmacs-clawtilla-ask "emoji-key" :text "+1")))
  (should-not (cmacs-clawtilla-ask "emoji-key" :text "two words")))

(ert-deftest cmacs-clawtilla-rehearse-names-one-source ()
  "Every Rehearse action starts `rehearsal.start' with exactly one source."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-section nil t)
  (require 'cmacs-clawtilla-pages nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-section-rehearse))
  (let ((sent nil))
    (cmacs-clawtilla-tests--capturing sent
      (cl-letf (((symbol-function 'cmacs-clawtilla-section--row-id)
                 (lambda () "nightly")))
        (with-temp-buffer
          (setq-local cmacs-clawtilla-section--page "routines")
          (cmacs-clawtilla-section-rehearse)
          (setq-local cmacs-clawtilla-section--page "triggers")
          (cmacs-clawtilla-section-rehearse)))
      (cmacs-clawtilla-rehearse-form "scout" "check the build" "0.50"))
    (setq sent (nreverse sent))
    (should (equal '("rehearsal.start" (routine_id . "nightly")) (nth 0 sent)))
    ;; A trigger is fired with an empty sample body.
    (should (equal '("rehearsal.start" (trigger_id . "nightly") (payload . ""))
                   (nth 1 sent)))
    (should (equal '("rehearsal.start" (agent_id . "scout")
                     (brief . "check the build") (budget_usd . "0.50"))
                   (nth 2 sent)))
    (should-error (cmacs-clawtilla-rehearse-form "scout" "x" "lots")
                  :type 'user-error)))

(ert-deftest cmacs-clawtilla-rehearsal-report-marks-held-calls ()
  "A report is libclawt's text, with the stubbed calls marked held."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--ask)))
  (let* ((report (concat
                  "{\"id\":\"r1\",\"state\":\"finished\",\"source\":"
                  "{\"kind\":\"brief\",\"id\":\"\",\"agent\":\"scout\"},"
                  "\"budget_usd\":1.0,\"spent_usd\":0.1,\"calls\":["
                  "{\"at\":1700000000,\"agent\":\"scout\",\"copy\":\"c1\","
                  "\"tool\":\"send_mail\",\"disposition\":\"stub\","
                  "\"label\":\"send mail\",\"would_have\":\"to bob\"},"
                  "{\"at\":1700000001,\"agent\":\"scout\",\"copy\":\"c1\","
                  "\"tool\":\"Read\",\"disposition\":\"run\","
                  "\"label\":\"read\"}],\"stubbed\":1,\"contained\":0}"))
         (view (cmacs-clawtilla-ask-parsed "rehearsal-report"
                                           :report (cons :json report)))
         (lines (split-string (alist-get 'text view) "\n")))
    (should (stringp (alist-get 'line view)))
    (should-not (alist-get 'running view))
    (should (alist-get 'held view))
    ;; Every line marked held is about the stubbed call.
    (dolist (n (alist-get 'held view))
      (should (< n (length lines))))
    (should (eq t (alist-get 'running
                             (cmacs-clawtilla-ask-parsed
                              "rehearsal-summary"
                              :summary (cons :json
                                             "{\"id\":\"r2\",\"state\":\"running\"}")))))))

(ert-deftest cmacs-clawtilla-best-of-ranks-the-group ()
  "Accept the pick, choose and reject all send `task.rank' for the group."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-tasks nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-tasks-accept-pick))
  (let ((sent nil))
    (cl-letf (((symbol-function 'cmacs-clawtilla-tasks--send)
               (lambda (kind payload &optional _said)
                 (push (cons kind payload) sent)))
              ((symbol-function 'y-or-n-p) (lambda (&rest _) t))
              ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (with-temp-buffer
        (cmacs-clawtilla-page-mode)
        (setq cmacs-clawtilla-page--data
              (list (list 'task
                          '((task (id . "t2") (group_id . "g1"))
                            (group (pick . "t3") (state . "done")
                                   (candidates ((id . "t2")) ((id . "t3")))))
                          "{}" nil)))
        (cmacs-clawtilla-tasks-accept-pick)
        (cmacs-clawtilla-tasks-choose-candidate "t2")
        (cmacs-clawtilla-tasks-reject-all)))
    (should (equal '(("task.rank" (task . "g1") (pick . "reject"))
                     ("task.rank" (task . "g1") (pick . "t2"))
                     ("task.rank" (task . "g1") (pick . "accept")))
                   sent))))

(ert-deftest cmacs-clawtilla-why-draws-hops-with-links ()
  "A `provenance.why' answer is drawn hop by hop, each with its links."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-tasks nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-tasks--insert-why))
  (with-temp-buffer
    (cmacs-clawtilla-tasks--insert-why
     '(((commit (short . "abc123") (summary . "fix the parser"))
        (hops ((label . "request") (text . "please fix it")
               (task . "t1") (room . "dm:user:chief") (agent . "chief"))
              ((label . "delegated") (text . "fix parser.c") (agent . "scout")))
        (checks "the commit is on the task's branch"))))
    (should (string-match-p "abc123" (buffer-string)))
    (should (string-match-p "please fix it" (buffer-string)))
    (goto-char (point-min))
    (let ((buttons 0))
      (while (next-button (point))
        (goto-char (next-button (point)))
        (setq buttons (1+ buttons)))
      ;; task, room and agent on the first hop; the agent on the second.
      (should (= 4 buttons)))))

(ert-deftest cmacs-clawtilla-diff-line-locates-its-file ()
  "Which file and line a line of a diff is, is the library's answer."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--ask)))
  (let ((diff (concat "diff --git a/x.c b/x.c\n--- a/x.c\n+++ b/x.c\n"
                      "@@ -1,2 +1,3 @@\n int a;\n+int b;\n int c;\n")))
    (should (equal '((path . "x.c") (line . 2))
                   (cmacs-clawtilla-ask-parsed "diff-locate" :diff diff
                                               :index 5)))
    ;; A header is in no current file.
    (should-not (cmacs-clawtilla-ask "diff-locate" :diff diff :index 0))))

(ert-deftest cmacs-clawtilla-vnc-viewer-asks-then-launches ()
  "The viewer address comes from `computer.viewer' at the moment of asking."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-computer nil t)
  (skip-unless (fboundp 'cmacs-clawtilla-computer-vnc-viewer))
  (let ((sent nil) (launched nil))
    (cl-letf (((symbol-function 'cmacs-clawtilla-request)
               (lambda (_conn kind &optional payload callback)
                 (push (cons kind payload) sent)
                 (funcall callback '((uri . "vnc://127.0.0.1:5901")
                                     (password . "secret"))
                          nil)))
              ((symbol-function 'cmacs-clawtilla-current)
               (lambda () 'test-connection))
              ((symbol-function 'cmacs-clawtilla--vnc-viewer-launch)
               (lambda (&rest args) (setq launched args) t)))
      (with-temp-buffer
        (setq-local cmacs-clawtilla-computer--agent "scout")
        (cmacs-clawtilla-computer-vnc-viewer)))
    (should (equal '(("computer.viewer" (agent . "scout"))) sent))
    (should (equal '("vnc://127.0.0.1:5901" "secret") launched))))

(ert-deftest cmacs-clawtilla-vnc-viewer-refuses-a-bad-address ()
  "A viewer address that is not vnc://HOST:PORT is refused, with a reason."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--vnc-viewer-launch)))
  ;; Refused before anything is spawned, so no viewer opens on the
  ;; desktop running the tests whatever is installed.
  (should-error (cmacs-clawtilla--vnc-viewer-launch "http://nope" nil))
  (should-error (cmacs-clawtilla--vnc-viewer-launch "vnc://host" "pw")))

(ert-deftest cmacs-clawtilla-routine-notify-choices-are-the-librarys ()
  "What a finished run's notification carries is libclawt's list."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla--enum)))
  (let ((nicks (cmacs-clawtilla-enum-nicks "routine-notify")))
    (should (= 3 (length nicks)))
    (should (member "full" nicks))))



;;;; A daemon that does not answer, and messages that are not taken.

(ert-deftest cmacs-clawtilla-requests-carry-a-timeout ()
  "Every request says how long to wait, and the slow ones wait longer."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((sent nil) (cmacs-clawtilla-request-timeout 7))
    (cl-letf (((symbol-function 'cmacs-clawtilla--connected-p) (lambda (_) t))
              ((symbol-function 'cmacs-clawtilla--request)
               (lambda (_h kind _p _cb &optional timeout)
                 (push (cons kind timeout) sent))))
      (let ((conn (cmacs-clawtilla--connection-create :handle 1)))
        (cmacs-clawtilla-request conn "agent.list")
        (cmacs-clawtilla-request-raw conn "agent.get")
        (cmacs-clawtilla-request conn "integration.matrix_login_await")
        (cmacs-clawtilla-request conn "computer.exec")))
    (should (equal '(("computer.exec" . 0)
                     ("integration.matrix_login_await" . 600)
                     ("agent.get" . 7) ("agent.list" . 7))
                   sent))
    (let ((cmacs-clawtilla-request-timeout 0))
      (should (= 0 (cmacs-clawtilla--timeout
                    "integration.matrix_login_await"))))))

(ert-deftest cmacs-clawtilla-refused-message-is-kept ()
  "What the daemon did not take comes back to the draft or the buffer."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((draft "started since") (callback nil)
        (parent (generate-new-buffer " *parent*")))
    (unwind-protect
        (cl-letf (((symbol-function 'cmacs-clawtilla-current) #'ignore)
                  ((symbol-function 'cmacs-clawtilla-chat--load) #'ignore)
                  ((symbol-function 'cmacs-clawtilla-chat--draft)
                   (lambda (&optional text) (when text (setq draft text)) draft))
                  ((symbol-function 'cmacs-clawtilla-request)
                   (lambda (_c _k _p cb) (setq callback cb))))
          (with-current-buffer parent
            (cmacs-clawtilla-chat--send
             "a long message"
             (lambda () (cmacs-clawtilla-chat--keep-unsent
                         parent "a long message"))))
          (funcall callback nil "the daemon refused that")
          (should (equal "a long message\n\nstarted since" draft))
          (with-temp-buffer
            (cmacs-clawtilla-chat-compose-mode)
            (setq-local cmacs-clawtilla-chat--parent parent
                        cmacs-clawtilla-chat--sent t)
            (funcall callback nil "the daemon refused that")
            (should (equal "a long message" (string-trim (buffer-string)))))
          ;; Taken: nothing comes back.
          (setq draft "")
          (funcall callback '((ok . t)) nil)
          (should (equal "" draft)))
      (kill-buffer parent))))

(ert-deftest cmacs-clawtilla-pairing-spares-an-unreadable-profile-file ()
  "A connections file that does not parse stops pairing before the code
is spent, and is left as it is.  In a child: the path is found once."
  (skip-unless (fboundp 'cmacs-clawtilla--pair))
  (let* ((home (make-temp-file "cmacs-clawtilla-pair" t))
         (file (expand-file-name "clawtilla/connections.yaml" home))
         (bad "connections: [\n  - name: \"mine\n")
         (process-environment
          (append (list (concat "HOME=" home) (concat "XDG_CONFIG_HOME=" home)
                        (concat "XDG_STATE_HOME=" home))
                  process-environment))
         (form
          '(let* ((dialled nil) (answer nil)
                  (server (make-network-process
                           :name "daemon" :server t :host "127.0.0.1"
                           :service t :family 'ipv4 :noquery t
                           :log (lambda (_s c _m) (setq dialled t)
                                  (delete-process c))))
                  (deadline (+ (float-time) 10)))
             (cmacs-clawtilla--pair "127.0.0.1"
                                    (process-contact server :service) "123456"
                                    (lambda (json err)
                                      (setq answer (list json err))))
             (while (and (not answer) (< (float-time) deadline))
               (accept-process-output nil 0.05))
             (princ (format "\nRESULT %S\n"
                            (list dialled (car answer)
                                  (stringp (cadr answer))))))))
    (unwind-protect
        (progn
          (make-directory (file-name-directory file) t)
          (write-region bad nil file nil 'quiet)
          (with-temp-buffer
            (call-process (expand-file-name invocation-name
                                            invocation-directory)
                          nil t nil "--batch" "-Q" "--eval"
                          (prin1-to-string form))
            (goto-char (point-min))
            (unless (re-search-forward "^RESULT " nil t)
              (ert-fail (buffer-string)))
            (should (equal '(nil nil t) (read (current-buffer)))))
          (should (equal bad (with-temp-buffer (insert-file-contents file)
                                               (buffer-string)))))
      (delete-directory home t))))


;;;; Matrix sign-in and verification, and a Grok bot in one step.

(defmacro cmacs-clawtilla-tests--answering (answers sent &rest body)
  "Run BODY with each request answered from ANSWERS, by kind.
Each answer is (DATA ERROR); a kind that is not there gets none.  SENT
collects (KIND . PAYLOAD), copied: a secret is wiped once it is sent."
  (declare (indent 2))
  `(cl-letf (((symbol-function 'cmacs-clawtilla-request)
              (lambda (_conn kind &optional payload callback)
                (push (cons kind
                            (if (stringp payload)
                                (json-parse-string (copy-sequence payload)
                                                   :object-type 'alist)
                              payload))
                      ,sent)
                (when-let* ((answer (assoc kind ,answers)))
                  (apply callback (cdr answer)))))
             ((symbol-function 'cmacs-clawtilla-current) (lambda () 'conn))
             ((symbol-function 'cmacs-clawtilla-display) #'ignore)
             ((symbol-function 'cmacs-clawtilla-value-at-point)
              (lambda (&rest _) '((name . "work"))))
             ((symbol-function 'run-at-time)
              (lambda (_time _repeat function &rest args)
                (apply function args))))
     ,@body))

(ert-deftest cmacs-clawtilla-matrix-browser-sign-in ()
  "Single sign-on opens the homeserver's page and waits for that flow."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-settings)
  (let* ((sent nil) (opened nil)
         (answers
          `(("integration.matrix_flows"
             ((flows . (((type . "password"))
                        ((type . "sso") (id . "gh") (name . "GitHub"))))) nil)
            ("integration.matrix_login"
             ((authorize_url . "https://hs.example/sso") (flow . "f1")) nil))))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "GitHub"))
              ((symbol-function 'browse-url)
               (lambda (url &rest _) (push url opened))))
      (cmacs-clawtilla-tests--answering answers sent
        (cmacs-clawtilla-settings-matrix-sign-in "https://hs.example")
        (should (equal '("https://hs.example/sso") opened))
        (let ((login (cdr (assoc "integration.matrix_login" sent))))
          (should (equal "work" (alist-get 'integration login)))
          (should (equal "sso" (alist-get 'flow login)))
          (should (equal "gh" (alist-get 'idp login))))
        (should (equal '((flow . "f1"))
                       (cdr (assoc "integration.matrix_login_await" sent))))
        ;; The server names the page; only a web page is opened.
        (setq opened nil)
        (setcdr (cadr answers)
                '(((authorize_url . "file:///etc/passwd") (flow . "f2")) nil))
        (cmacs-clawtilla-settings-matrix-sign-in "")
        (should-not opened)))))

(ert-deftest cmacs-clawtilla-matrix-password-is-sent-and-wiped ()
  "A homeserver that says nothing still takes a password, kept nowhere."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-settings)
  (let ((sent nil) (password (copy-sequence "hunter2")))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "@me:hs"))
              ((symbol-function 'read-passwd) (lambda (&rest _) password)))
      (cmacs-clawtilla-tests--answering
          '(("integration.matrix_flows" nil "no answer")) sent
        (cmacs-clawtilla-settings-matrix-sign-in "")
        (let ((login (cdr (assoc "integration.matrix_login" sent))))
          (should (equal "work" (alist-get 'integration login)))
          (should (equal "@me:hs" (alist-get 'user login)))
          (should (equal "hunter2" (alist-get 'password login))))
        (should-not (string-search "hunter2" password))))))

(ert-deftest cmacs-clawtilla-matrix-verification-frames ()
  "Starting and asking about verification name the agent as the daemon does."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-settings)
  (let ((sent nil) (said nil)
        (answers '(("matrix.verify.status"
                    ((can_verify . t) (linked . t) (recovery_key_saved . t)
                     (recovery_key_file . "/keys/scout")) nil))))
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args)
                 (setq said (and format (apply #'format format args))))))
      (cmacs-clawtilla-tests--answering answers sent
        (cmacs-clawtilla-settings-matrix-verify "scout" "@me:hs" "")
        (should (equal '((agent . "scout") (user . "@me:hs"))
                       (cdr (assoc "matrix.verify.start" sent))))
        (should-error (cmacs-clawtilla-settings-matrix-verify "scout" "")
                      :type 'user-error)
        (cmacs-clawtilla-settings-matrix-verify-status "scout")
        (should (string-search "/keys/scout" said))))))

(ert-deftest cmacs-clawtilla-verification-takes-only-its-options ()
  "A device verification is answered from its options, never by typing."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-section)
  (let ((kind "matrix_verification") (required 'unasked))
    (cl-letf (((symbol-function 'cmacs-clawtilla-section-at-point)
               (lambda ()
                 (list :value (list (cons 'kind kind)
                                    '(question . "Do they match?")
                                    '(options "Match" "Does not match")))))
              ((symbol-function 'read-string) (lambda (&rest _) "typed"))
              ((symbol-function 'completing-read)
               (lambda (_prompt _options &optional _predicate require &rest _)
                 (setq required require) "Match")))
      (should (equal "Match" (cmacs-clawtilla-section--read-answer)))
      (should (eq t required))
      (setq kind "question")
      (should (equal "typed" (cmacs-clawtilla-section--read-answer))))))

(ert-deftest cmacs-clawtilla-recovery-key-is-shown-once ()
  "The recovery key is in one buffer, which q kills, and nowhere else."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-settings)
  (let ((sent nil) (said nil) (password (copy-sequence "hunter2"))
        (answers (list (list "matrix.verify.bootstrap"
                             (list (cons 'recovery_key
                                         (copy-sequence "EsTc abcd"))
                                   (cons 'recovery_key_file "/keys/scout"))
                             nil))))
    (cl-letf (((symbol-function 'yes-or-no-p) #'ignore)
              ((symbol-function 'message)
               (lambda (format &rest args)
                 (push (and format (apply #'format format args)) said))))
      (cmacs-clawtilla-tests--answering answers sent
        ;; Resetting identities is asked about, and no is no.
        (should-error (cmacs-clawtilla-settings-matrix-cross-sign
                       "scout" (copy-sequence "x") t)
                      :type 'user-error)
        (should-not sent)
        (cmacs-clawtilla-settings-matrix-cross-sign "scout" password)
        (should-not (assq 'reset (cdar sent)))
        (should-not (string-search "hunter2" password))
        (let ((buffer (get-buffer "*clawtilla recovery key*")))
          (should buffer)
          (with-current-buffer buffer
            (should (string-search "EsTc abcd" (buffer-string)))
            (should (string-search "/keys/scout" (buffer-string)))
            (should (eq t buffer-undo-list))
            (should (eq 'cmacs-clawtilla-discard-text (key-binding "q"))))
          (save-window-excursion
            (switch-to-buffer buffer)
            (cmacs-clawtilla-discard-text))
          (should-not (buffer-live-p buffer)))
        (should-not (cl-some (lambda (m) (and m (string-search "EsTc" m)))
                             said))))))

(ert-deftest cmacs-clawtilla-grok-setup-in-one-step ()
  "Setting a bot up sends its routine and shows what to paste, once."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-grok)
  (let ((sent nil) (key (copy-sequence "rk-secret"))
        (answers '(("grok.setup" ((text . "INSTRUCTIONS and mcp-key")
                                  (secret_shown_once . t) (rotated . t)
                                  (notice . "The old key stopped working."))
                    nil))))
    (cmacs-clawtilla-tests--answering answers sent
      (cl-letf (((symbol-function 'cmacs-clawtilla-section--load) #'ignore))
        (should-error (cmacs-clawtilla-grok-setup "bot" "" "k")
                      :type 'user-error)
        (cmacs-clawtilla-grok-setup "bot" "https://grok.example/hook" key)
        (should (equal '((bot . "bot")
                         (routine_url . "https://grok.example/hook")
                         (routine_key . "rk-secret"))
                       (cdr (assoc "grok.setup" sent))))
        (should-not (string-search "rk-secret" key))
        (with-current-buffer "*clawtilla paste this into Grok*"
          (should (string-search "INSTRUCTIONS" (buffer-string)))
          (should (string-search "only time" (buffer-string)))
          (should (string-search "The old key stopped" (buffer-string)))
          (should-not (string-search "rk-secret" (buffer-string)))
          (cmacs-clawtilla-discard-text))))))

(ert-deftest cmacs-clawtilla-settings-name-what-the-daemon-reads ()
  "Integrations and connectors go by `name', a team by `team'."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-settings)
  (let ((sent nil) (key (copy-sequence "k")))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
              ((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
              ((symbol-function 'cmacs-clawtilla-settings--reload)
               (lambda (&rest _) #'ignore)))
      (cmacs-clawtilla-tests--answering nil sent
        (cmacs-clawtilla-settings-integration-remove)
        (cmacs-clawtilla-settings-connector-key key)
        (cmacs-clawtilla-settings-revoke)
        (cmacs-clawtilla-settings-health "scout")
        (cmacs-clawtilla-settings-matrix-rooms)))
    (dolist (kind '("integration.remove" "connector.key" "connector.revoke"))
      (should (equal "work" (alist-get 'name (cdr (assoc kind sent))))))
    (should (equal '((agent . "scout") (integration . "work"))
                   (cdr (assoc "integration.health" sent))))
    (should (equal '((integration . "work"))
                   (cdr (assoc "integration.matrix_rooms" sent))))))

;;;; Up to clawtilla 0.102: a daemon to talk to.

;; Every file of it now: one autoloaded inside a `cl-letf' puts back what
;; the test stubbed.
(when (cmacs-clawtilla-tests--available-p)
  (require 'cmacs-clawtilla-init))

(defun cmacs-clawtilla-tests--until (predicate &optional seconds)
  "Wait until PREDICATE holds, at most SECONDS (10); return what it did."
  (let ((deadline (+ (float-time) (or seconds 10))) value)
    (while (and (not (setq value (funcall predicate)))
                (< (float-time) deadline))
      (accept-process-output nil 0.02))
    value))

(defun cmacs-clawtilla-tests--daemon (path answer)
  "Listen on the socket PATH as a daemon would.
ANSWER is called with (KIND PAYLOAD) and returns the reply's payload, an
alist, or a string to refuse with; a nil payload is an empty one, and
`none' is no reply at all."
  (make-network-process
   :name "clawtilla-test-daemon" :server t :service path :family 'local
   :noquery t :coding 'utf-8-unix
   :filter
   (lambda (process chunk)
     (let ((text (concat (process-get process 'rest) chunk)) end)
       (while (setq end (string-search "\n" text))
         (let* ((frame (json-parse-string (substring text 0 end)
                                          :object-type 'alist))
                (said (funcall answer (alist-get 'kind frame)
                               (alist-get 'payload frame))))
           (setq text (substring text (1+ end)))
           (unless (eq said 'none)
             (process-send-string
              process
              (concat (json-serialize
                     `((v . 1) (kind . ,(alist-get 'kind frame))
                       (id . ,(alist-get 'id frame))
                       ,@(if (stringp said)
                             `((ok . :false) (code . 1) (error . ,said))
                           `((ok . t)
                             (payload . ,(or said (make-hash-table)))))))
                    "\n")))))
       (process-put process 'rest text)))))

(defun cmacs-clawtilla-tests--say (server subject kind detail)
  "Have the daemon SERVER tell its clients KIND about SUBJECT with DETAIL."
  (dolist (process (process-list))
    (when (and (eq (process-type process) 'network)
               (not (eq process server))
               (string-prefix-p (process-name server) (process-name process)))
      (process-send-string
       process
       (concat (json-serialize
                `((v . 1) (kind . "event")
                  (payload . ((id . "1") (kind . ,kind) (subject . ,subject)
                              (detail . ,detail)))))
               "\n")))))

(defmacro cmacs-clawtilla-tests--with-daemon (spec &rest body)
  "Run BODY with HANDLE connected to a daemon answering with ANSWER.
SPEC is (HANDLE SERVER DIR ANSWER); DIR is a directory of the test's own."
  (declare (indent 1))
  (pcase-let ((`(,handle ,server ,dir ,answer) spec))
    `(let* ((,dir (make-temp-file "cmacs-clawt" t))
            (,server (cmacs-clawtilla-tests--daemon
                      (expand-file-name "s" ,dir) ,answer))
            (up nil)
            (,handle (cmacs-clawtilla--connect-local
                      (expand-file-name "s" ,dir)
                      (lambda (_json err) (setq up (or err t))))))
       (unwind-protect
           (progn
             (cmacs-clawtilla-tests--until (lambda () up))
             (should (eq t up))
             ,@body)
         (cmacs-clawtilla--close ,handle)
         (delete-process ,server)
         (delete-directory ,dir t)))))

(ert-deftest cmacs-clawtilla-files-travel-in-pieces ()
  "A large file is sent and fetched in pieces, whole and private.
A frame holds a few MiB; one bigger than that never arrived."
  (skip-unless (fboundp 'cmacs-clawtilla--file-put))
  (let* ((bytes (apply #'concat (make-list 40960 (unibyte-string
                                                  0 255 10 13 7 128 200 65
                                                  1 2 3 4 5 6 7 8))))
         (bytes (apply #'concat (make-list 14 bytes)))
         (held "") (kinds nil) (piece (* 1024 1024)))
    (cmacs-clawtilla-tests--with-daemon
        (handle server dir
                (lambda (kind payload)
                  (push kind kinds)
                  (pcase kind
                    ("attachment.begin" '((upload . "u1")))
                    ((or "attachment.piece" "attachment.put")
                     (setq held (concat held (base64-decode-string
                                              (alist-get 'data payload))))
                     '((id . "a1") (name . "big.bin")))
                    ("attachment.get"
                     (if (equal (alist-get 'id payload) "gone")
                         "no such file"
                       (let ((from (or (alist-get 'offset payload) 0)))
                         `((name . "big.bin") (bytes . ,(length held))
                           (offset . ,from)
                           (base64 . ,(base64-encode-string
                                       (substring held from
                                                  (min (length held)
                                                       (+ from piece)))
                                       t)))))))))
      (let ((from (expand-file-name "big.bin" dir))
            (to (expand-file-name "copy.bin" dir))
            (answer nil))
        (let ((coding-system-for-write 'binary))
          (write-region bytes nil from nil 'quiet))
        (should (cmacs-clawtilla--file-put
                 handle "ada" from (lambda (json err)
                                     (setq answer (list json err)))))
        (cmacs-clawtilla-tests--until (lambda () answer) 30)
        (should-not (cadr answer))
        (should (member "attachment.begin" kinds))
        (should (> (seq-count (lambda (k) (equal k "attachment.piece")) kinds)
                   1))
        (should (equal bytes held))
        (setq answer nil)
        (should (cmacs-clawtilla--file-get
                 handle "a1" to (lambda (json err)
                                  (setq answer (list json err)))))
        (cmacs-clawtilla-tests--until (lambda () answer) 30)
        (should-not (cadr answer))
        (should (equal #o600 (file-modes to)))
        (should (equal bytes (with-temp-buffer
                               (set-buffer-multibyte nil)
                               (insert-file-contents-literally to)
                               (buffer-string))))
        ;; One that is not there says so, and leaves no file behind.
        (setq answer nil)
        (cmacs-clawtilla--file-get handle "gone"
                                   (expand-file-name "none" dir)
                                   (lambda (json err)
                                     (setq answer (list json err))))
        (cmacs-clawtilla-tests--until (lambda () answer))
        (should (string-match-p "no such file" (cadr answer)))
        (should-not (file-exists-p (expand-file-name "none" dir)))))))

(ert-deftest cmacs-clawtilla-view-lease-of-another-client-is-shown ()
  "A lease another client made is said here, and is not this Emacs's."
  (skip-unless (fboundp 'cmacs-clawtilla--view-follow))
  (cmacs-clawtilla-tests--with-daemon
      (handle server dir
              (lambda (kind _payload)
                (when (equal kind "view.list")
                  '((leases . [((lease . "v1") (room . "r1") (agent . "ada")
                                (drive . t) (expires_at . 9999999999)
                                (endpoints . [((name . "gowl")
                                               (tools . []))]))])))))
    (should-not (cmacs-clawtilla--view-lease handle "r1" nil))
    (cmacs-clawtilla--view-follow handle)
    (let ((lease (cmacs-clawtilla-tests--until
                  (lambda () (cmacs-clawtilla--view-lease handle "r1" nil)))))
      (should lease)
      (setq lease (cmacs-clawtilla--parse lease))
      (should (equal "ada" (alist-get 'agent lease)))
      (should (eq t (alist-get 'drive lease)))
      (should-not (eq t (alist-get 'mine lease)))
      (should (stringp (alist-get 'label lease)))
      (should (string-prefix-p "#" (alist-get 'color lease))))
    ;; What is not ours is never looked at for a line to send along.
    (should-not (cmacs-clawtilla--view-context handle "r1" nil #'ignore))))

(ert-deftest cmacs-clawtilla-screen-is-offered-by-a-person-only ()
  "Showing the screen, asking about it and its settings refuse a timer.
Batch Lisp is the program the user started; a timer's is anybody's."
  (skip-unless (fboundp 'cmacs-clawtilla--view-offer))
  (cmacs-clawtilla-tests--with-daemon
      (handle server dir (lambda (&rest _) nil))
    (let ((said nil))
      (run-at-time
       0 nil
       (lambda ()
         (setq said
               (mapcar
                (lambda (form)
                  (condition-case err (progn (apply form) 'let-through)
                    (error (error-message-string err))))
                (list (list #'cmacs-clawtilla--view-offer handle "r1" nil t
                            #'ignore)
                      (list #'cmacs-clawtilla--point-send 1 nil "hi" #'ignore)
                      (list #'cmacs-clawtilla--point-set "deny" "" #'ignore
                            (expand-file-name "point.yaml" dir)))))))
      (cmacs-clawtilla-tests--until (lambda () said))
      (should (= 3 (length said)))
      (dolist (answer said) (should (stringp answer)))
      (should-not (file-exists-p (expand-file-name "point.yaml" dir))))))

(ert-deftest cmacs-clawtilla-point-settings-are-kept-in-their-file ()
  "A setting is written to point.yaml and read back; a bad one is refused."
  (skip-unless (fboundp 'cmacs-clawtilla--point-set))
  (let* ((dir (make-temp-file "cmacs-point" t))
         (file (expand-file-name "point.yaml" dir))
         (read (lambda (key)
                 (alist-get
                  'value
                  (seq-find (lambda (s) (equal key (alist-get 'key s)))
                            (alist-get 'settings
                                       (cmacs-clawtilla-ask-parsed
                                        "point-settings" :path file))))))
         (set (lambda (key text)
                (let ((answer nil))
                  (cmacs-clawtilla--point-set
                   key text (lambda (json err) (setq answer (list json err)))
                   file)
                  (cmacs-clawtilla-tests--until (lambda () answer))
                  answer))))
    (unwind-protect
        (progn
          (should (funcall read "view_minutes"))
          (should-not (cadr (funcall set "view_minutes" "7")))
          (should (equal "7" (funcall read "view_minutes")))
          (should (stringp (cadr (funcall set "view_minutes" "soon"))))
          (should (equal "7" (funcall read "view_minutes"))))
      (delete-directory dir t))))


;;;; Emoji to compare.

(defconst cmacs-clawtilla-tests--verification
  (json-serialize
   `[((id . "mxv-1") (agent . "chief") (kind . "matrix_verification")
      (question . "Matrix device verification")
      (options . ["match" "mismatch" "cancel"]) (urgent . t)
      (verification
       . ((id . "flow-1") (state . "sas") (other_user . "@me:example.org")
          (other_device . "DEV1") (we_started . t)
          (emoji . [((symbol . "🐶") (name . "Dog"))
                    ((symbol . "🚀") (name . "Rocket"))
                    ((symbol . "🎸") (name . "Guitar"))
                    ((symbol . "❤️") (name . "Heart"))
                    ((symbol . "🌵") (name . "Cactus"))
                    ((symbol . "🔑") (name . "Key"))
                    ((symbol . "🐧") (name . "Penguin"))])
          (decimals . [1234 5678 9012]))))])
  "Decisions with one device verification waiting for its emoji.")

(ert-deftest cmacs-clawtilla-verification-prompt-opens-answers-closes ()
  "The emoji come up, are answered once, and go when it is settled."
  (skip-unless (fboundp 'cmacs-clawtilla--verify-list))
  (cmacs-clawtilla-tests--with-daemon
      (handle server dir (lambda (&rest _) nil))
    (let ((conn (cmacs-clawtilla--connection-create :name "t" :handle handle))
          (sent nil))
      (cl-letf (((symbol-function 'cmacs-clawtilla-request)
                 (lambda (_conn kind payload &rest _)
                   (push (cons kind payload) sent)))
                ((symbol-function 'display-buffer) #'ignore))
        (cmacs-clawtilla-verify--apply
         conn (cmacs-clawtilla--parse
               (cmacs-clawtilla--verify-list
                handle cmacs-clawtilla-tests--verification)))
        (let ((buffer (cmacs-clawtilla-verify--buffer conn "mxv-1")))
          (should buffer)
          (with-current-buffer buffer
            (should (string-match-p "Penguin" (buffer-string)))
            (should (string-match-p "1234" (buffer-string)))
            ;; Not one of its answers.
            (should-error (cmacs-clawtilla-verify-answer "yes")
                          :type 'user-error)
            (goto-char (point-min))
            (should (next-button (point)))
            (cmacs-clawtilla-verify-answer "match")
            (should-not (next-button (point-min)))
            (should-error (cmacs-clawtilla-verify-answer "match")
                          :type 'user-error))
          (should (equal '("decision.answer")  (mapcar #'car sent)))
          (should (equal "match" (alist-get 'answer (cdar sent))))
          (should (equal "mxv-1" (alist-get 'decision (cdar sent))))
          (cmacs-clawtilla-verify--apply
           conn (cmacs-clawtilla--parse
                 (cmacs-clawtilla--verify-settled handle "mxv-1" "match")))
          (should-not (buffer-live-p buffer)))))))


;;;; The rest of what those releases added.

(ert-deftest cmacs-clawtilla-confined-tools-row-and-reset ()
  "Whether an agent's tools are confined is shown, and changing it says reset."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((words (cmacs-clawtilla-ask-parsed "confine-tools")))
    (dolist (key '(label explanation badge reset_note))
      (should (stringp (alist-get key words)))))
  (let ((sent nil) (asked nil))
    (cmacs-clawtilla-tests--answering
        '(("agent.set" ((ok . t)) nil)) sent
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (prompt) (setq asked prompt) t))
                ((symbol-function 'cmacs-clawtilla-agent--load) #'ignore))
        (with-temp-buffer
          (setq-local cmacs-clawtilla-agent--id "ada")
          (setq-local cmacs-clawtilla-agent--data
                      '((id . "ada") (state . "running")))
          (cmacs-clawtilla-agent-confine-tools t))))
    (should (stringp asked))
    (let ((set (cdr (assoc "agent.set" sent))))
      (should (equal "computer.confine_tools" (alist-get 'key set))))
    (should (assoc "agent.reset" sent))))

(ert-deftest cmacs-clawtilla-external-agent-is-not-started-here ()
  "An agent that runs elsewhere has no process here to act on."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((sent nil))
    (cmacs-clawtilla-tests--answering nil sent
      (cl-letf (((symbol-function 'cmacs-clawtilla-value-at-point)
                 (lambda (&rest _) '((id . "bob") (state . "external"))))
                ((symbol-function 'cmacs-clawtilla-fleet--agent-id)
                 (lambda (&rest _) "bob")))
        (dolist (command '(cmacs-clawtilla-fleet-start
                           cmacs-clawtilla-fleet-stop
                           cmacs-clawtilla-fleet-restart))
          (should-error (funcall command) :type 'user-error))))
    (should-not sent)))

(ert-deftest cmacs-clawtilla-waiting-marks-move-without-a-redraw ()
  "Only a display property changes, and nothing ticks with nobody waiting."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((buffer (generate-new-buffer " *clawt dots*"))
        (cmacs-clawtilla-fleet--dots-tick 0)
        (cmacs-clawtilla-fleet--dots-timer nil))
    (unwind-protect
        (save-window-excursion
          (with-current-buffer buffer
            (cmacs-clawtilla-fleet-mode)
            (let ((inhibit-read-only t))
              (insert "ada " (propertize "." 'cmacs-clawtilla-dots t) " x"))
            (set-buffer-modified-p nil))
          (switch-to-buffer buffer)
          (let ((text (buffer-string)) (seen nil))
            (dotimes (_ 6)
              (cmacs-clawtilla-fleet--dots-step)
              (push (get-text-property 5 'display) seen))
            (should (equal-including-properties
                     (substring-no-properties text)
                     (buffer-substring-no-properties (point-min) (point-max))))
            (should (> (length (delete-dups seen)) 1))
            (should-not (get-text-property 1 'display))
            (should-not (buffer-modified-p)))
          (setq cmacs-clawtilla-fleet--dots-timer (run-at-time 999 nil #'ignore))
          (let ((inhibit-read-only t)) (erase-buffer))
          (cmacs-clawtilla-fleet--dots-step)
          (should-not cmacs-clawtilla-fleet--dots-timer))
      (kill-buffer buffer))))

(ert-deftest cmacs-clawtilla-integration-form-follows-the-library ()
  "Fields that do not apply are not asked, and a pasted secret is refused."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let* ((fields (cmacs-clawtilla-ask-parsed "integration-fields"
                                             :type "matrix"))
         (secret (seq-find (lambda (f) (equal "secret" (alist-get 'kind f)))
                           fields)))
    (should fields)
    (dolist (field fields)
      (should (stringp (alist-get 'key field)))
      (should (stringp (alist-get 'label field)))
      ;; One that depends on another is out until that one says so.
      (when (alist-get 'when_key field)
        (should-not (cmacs-clawtilla-settings--field-applies-p field nil))
        (should (cmacs-clawtilla-settings--field-applies-p
                 field (list (cons (alist-get 'when_key field)
                                   (alist-get 'when_value field)))))))
    (should secret)
    (should-error (cmacs-clawtilla-settings--integration-payload
                   "matrix" (list (cons (alist-get 'label secret)
                                        "hunter2")))
                  :type 'user-error)
    (should (cmacs-clawtilla-settings--integration-payload
             "matrix" (list (cons (alist-get 'label secret)
                                  "env:MATRIX_TOKEN"))))
    ;; A no and an emptied list reach the daemon as that.
    (cl-flet ((sent (key value)
                (cmacs-clawtilla--encode
                 (cmacs-clawtilla-settings--integration-payload
                  "matrix"
                  (list (cons (alist-get
                               'label
                               (seq-find (lambda (f)
                                           (equal key (alist-get 'key f)))
                                         fields))
                              value))))))
      (should (equal "{\"encryption\":false}" (sent "encryption" "false")))
      (should (equal "{\"rooms\":[]}" (sent "rooms" ""))))))

(ert-deftest cmacs-clawtilla-team-takes-agents-of-linked-fleets ()
  "An agent of another fleet joins and leaves a team by its AGENT@ALIAS."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((sent nil))
    (cmacs-clawtilla-tests--answering nil sent
      (cl-letf (((symbol-function 'cmacs-clawtilla-settings--row-id)
                 (lambda (&rest _) "docs"))
                ((symbol-function 'cmacs-clawtilla-settings--reload)
                 (lambda (&rest _) #'ignore)))
        (cmacs-clawtilla-settings-team-member-add "mary@studio" t)
        (cmacs-clawtilla-settings-team-member-remove "mary@studio")))
    (should (equal '(("team.member.remove" (team . "docs")
                      (ref . "mary@studio"))
                     ("team.member.add" (team . "docs") (ref . "mary@studio")
                      (lead . t)))
                   sent))))

(ert-deftest cmacs-clawtilla-spend-chart-asks-and-draws ()
  "The chart's requests and bars are libclawt's; the agent only narrows tags."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (cl-flet ((payload (view trend)
              (cmacs-clawtilla--parse
               (cmacs-clawtilla-ask "usage-chart-payload" :view view
                                    :period (cmacs-clawtilla-ask
                                             "usage-chart-default")
                                    :agent "ada" :trend trend))))
    (dolist (view (cmacs-clawtilla-enum-nicks "usage-chart-view"))
      (should (alist-get 'by (payload view :false)))
      (should (equal (and (string-match-p "tag" view) "ada")
                     (alist-get 'agent (payload view :false))))))
  ;; Parts of a bar never add up past it, and a little is not nothing.
  (should (= 40 (length (cmacs-clawtilla-spend-chart--bar
                         '((333 . "#111111") (333 . "#222222")
                           (334 . "#333333"))))))
  (should (= 1 (length (cmacs-clawtilla-spend-chart--bar '((1 . "#111111"))))))
  (should (string-empty-p (cmacs-clawtilla-spend-chart--bar '((0 . nil))))))

(ert-deftest cmacs-clawtilla-screen-line-goes-with-the-message ()
  "What is on the screen heads a message only while this Emacs shows it."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((mine nil) (body nil)
        (conn (cmacs-clawtilla--connection-create :name "t" :handle 1)))
    (cl-letf (((symbol-function 'cmacs-clawtilla-view-lease)
               (lambda (&rest _) `((mine . ,mine))))
              ((symbol-function 'cmacs-redact-capture-refused-p) #'ignore)
              ((symbol-function 'cmacs-redact-text) #'identity)
              ((symbol-function 'cmacs-clawtilla--view-context)
               (lambda (_h _r _a callback)
                 (funcall callback "{\"line\":\"[on screen: foot]\"}" nil)
                 t)))
      (cmacs-clawtilla-view-decorate conn "r" nil "hello"
                                     (lambda (text) (setq body text)))
      (should (equal "hello" body))
      (setq mine t)
      (cmacs-clawtilla-view-decorate conn "r" nil "hello"
                                     (lambda (text) (setq body text)))
      (should (equal "[on screen: foot]\n\nhello" body))
      ;; Something excluded is on the screen: the message goes alone.
      (cl-letf (((symbol-function 'cmacs-redact-capture-refused-p)
                 (lambda (&rest _) t)))
        (cmacs-clawtilla-view-decorate conn "r" nil "hello"
                                       (lambda (text) (setq body text))))
      (should (equal "hello" body)))))

(ert-deftest cmacs-clawtilla-point-keeps-excluded-windows-out ()
  "A window the filters exclude, or rewrite, is dropped and never opened."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((dropped nil) (opened nil)
        (capture "{\"id\":7,\"app\":\"foot\",\"title\":\"secret plan\"}")
        (window (lambda (app title) (cons app title))))
    (cl-letf (((symbol-function 'cmacs-clawtilla-current) (lambda () 'conn))
              ((symbol-function 'cmacs-redact-capture-refused-p) #'ignore)
              ((symbol-function 'cmacs-redact-window)
               (lambda (app title) (funcall window app title)))
              ((symbol-function 'cmacs-clawtilla--point-capture)
               (lambda (_identify callback) (funcall callback capture nil)))
              ((symbol-function 'cmacs-clawtilla--point-drop)
               (lambda (id) (push id dropped)))
              ((symbol-function 'cmacs-clawtilla-point--open)
               (lambda (&rest args) (push args opened))))
      (cmacs-clawtilla-point)
      (should (and opened (not dropped)))
      (setq opened nil window #'ignore)
      (cmacs-clawtilla-point)
      (should (and (not opened) (equal '(7) dropped)))
      (setq dropped nil window (lambda (app _title) (cons app "[hidden]")))
      (cmacs-clawtilla-point)
      (should (and (not opened) (equal '(7) dropped))))))

;;;; Drawn.

(defmacro cmacs-clawtilla-tests--drawn (mode &rest body)
  "Run BODY, which draws, in a buffer in MODE; return the buffer's text."
  (declare (indent 1))
  `(with-temp-buffer
     (funcall ,mode)
     (setq-local cmacs-clawtilla-connection
                 (cmacs-clawtilla--connection-create
                  :name "test" :state 'connected))
     (let ((inhibit-read-only t)) ,@body)
     (buffer-string)))

(ert-deftest cmacs-clawtilla-fleet-draws-waiting-confined-and-remote ()
  "A waiting agent, a confined one, and a team's members elsewhere are seen."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let* ((agents "[{\"id\":\"ox\",\"name\":\"ox\",\"team\":\"forge\",\"state\":\"running\",\"confine_tools\":true,\"waiting\":true}]")
         (teams "[{\"id\":\"forge\",\"name\":\"forge\",\"remote_members\":[{\"ref\":\"mary@studio\",\"name\":\"Mary\"}]}]")
         (text (cmacs-clawtilla-tests--drawn #'cmacs-clawtilla-fleet-mode
                 (setq cmacs-clawtilla-fleet--agents
                       (cmacs-clawtilla--parse agents)
                       cmacs-clawtilla-fleet--agents-json agents
                       cmacs-clawtilla-fleet--agents-faithful
                       (cmacs-clawtilla-faithful agents)
                       cmacs-clawtilla-fleet--teams
                       (cmacs-clawtilla--parse teams)
                       cmacs-clawtilla-fleet--teams-json teams)
                 (cmacs-clawtilla-fleet--draw))))
    (should (string-match-p
             (regexp-quote (alist-get 'badge (cmacs-clawtilla-ask-parsed
                                              "confine-tools")))
             text))
    (should (string-match-p "mary@studio\\|Mary" text))
    (should (text-property-any 0 (length text) 'cmacs-clawtilla-dots t text))))

(ert-deftest cmacs-clawtilla-overview-draws-the-new-settings ()
  "Confined tools, and what to do with a refused draft, have rows to edit."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((text (cmacs-clawtilla-tests--drawn #'cmacs-clawtilla-agent-mode
                (setq cmacs-clawtilla-agent--id "ada"
                      cmacs-clawtilla-agent--data
                      '((id . "ada") (name . "ada") (state . "running")
                        (provider . "claude-code") (confine_tools . t)
                        (confine_tools_refusal . "it has no computer")))
                (cmacs-clawtilla-agent--draw-overview))))
    (should (string-match-p
             (regexp-quote (alist-get 'label (cmacs-clawtilla-ask-parsed
                                              "confine-tools")))
             text))
    (should (string-match-p "it has no computer" text))
    (should (string-match-p
             (regexp-quote (alist-get 'title (cmacs-clawtilla-ask-parsed
                                              "refused-drafts")))
             text))))

(ert-deftest cmacs-clawtilla-linked-fleet-draws-lead-and-tasks ()
  "The lead of a linked fleet's team is marked, and its open work listed."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((text (cmacs-clawtilla-tests--drawn #'cmacs-clawtilla-fleet-mode
                (cmacs-clawtilla-federation-draw-fleets
                 (json-serialize
                  '[((alias . "studio") (label . "Studio") (health . "ok")
                     (tier . "trusted")
                     (teams . [((id . "art") (name . "Art") (lead . "mary"))])
                     (agents . [((id . "mary") (name . "Mary") (team . "art")
                                 (ref . "mary@studio") (state . "running"))])
                     (tasks . [((id . "t1") (title . "Paint it")
                                (state . "running"))]))])))))
    (should (string-match-p "Mary.*lead" text))
    (should (string-match-p "Paint it" text))))

(ert-deftest cmacs-clawtilla-spend-chart-page-draws ()
  "The Spend page draws every view, from upstream's own replies."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let* ((dir (expand-file-name
               "../../deps/clawtilla/tests/fixtures/usage-chart/"
               (file-name-directory (locate-library "cmacs-clawtilla"))))
         (reply (lambda (name)
                  (with-temp-buffer
                    (insert-file-contents (expand-file-name name dir))
                    (buffer-string)))))
    (skip-unless (file-exists-p (expand-file-name "reply-agent.json" dir)))
    (pcase-dolist (`(,breakdown ,trend ,seen)
                   '(("reply-agent.json" "reply-day-agent.json" "worker")
                     ("reply-tag.json" "reply-day-tag.json" "feature")
                     ("reply-agent-tag.json" "reply-day-tag.json" "chief")
                     ("reply-model.json" "reply-day.json" nil)
                     ("reply-origin.json" nil nil)))
      (let ((text
             (cmacs-clawtilla-tests--drawn #'cmacs-clawtilla-page-mode
               (setq cmacs-clawtilla-page--name "spend-chart")
               (cl-letf (((symbol-function 'cmacs-clawtilla-page-text)
                          (lambda (key &rest _)
                            (pcase key
                              ('breakdown (funcall reply breakdown))
                              ('trend (and trend (funcall reply trend))))))
                         ((symbol-function 'cmacs-clawtilla-page-error)
                          #'ignore)
                         ((symbol-function 'cmacs-clawtilla-page-data)
                          (lambda (&rest _)
                            '(((id . "worker")
                               (color_resolved . "#112233"))))))
                 (cmacs-clawtilla-spend-chart--draw)))))
        (ert-info (breakdown)
          (should (string-match-p "█" text))
          (when seen (should (string-match-p seen text)))
          (when (getenv "CMACS_SHOW") (princ (concat "\n" text)))
          (should (eq (and trend t)
                      (and (string-match-p "Day by day" text) t))))))))

;;;; A link that is lost, and what a reply may do.

(defun cmacs-clawtilla-tests--hang-up (server)
  "Close every connection the daemon SERVER has."
  (dolist (process (process-list))
    (when (and (eq (process-type process) 'network)
               (not (eq process server))
               (string-prefix-p (process-name server) (process-name process)))
      (delete-process process))))

(ert-deftest cmacs-clawtilla-retry-never-holds-emacs-up ()
  "A daemon that takes the connection and says nothing costs no time here.
The library's own retry waits for it with the editor's loop."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let* ((phase 'up) (hellos 0) (states nil)
         (cmacs-clawtilla-state-functions
          (list (lambda (_handle state) (push state states)))))
    (cmacs-clawtilla-tests--with-daemon
        (handle server _dir
                (lambda (kind _payload)
                  (when (string-suffix-p ".hello" kind) (cl-incf hellos))
                  (cond ((eq phase 'silent) 'none)
                        ((string-suffix-p "subscribe" kind)
                         `((resumed . ,(if (eq phase 'again) :false t))
                           (cursor . 1))))))
      (let ((subscribed nil))
        (cmacs-clawtilla--subscribe handle 0 (lambda (&rest _) (setq subscribed t)))
        (should (cmacs-clawtilla-tests--until (lambda () subscribed))))
      (should-not (cmacs-clawtilla--reconnecting-p handle))
      (cmacs-clawtilla--set-auto-reconnect handle t)
      (setq phase 'silent hellos 0 states nil)
      (cmacs-clawtilla-tests--hang-up server)
      (should (cmacs-clawtilla-tests--until
               (lambda () (member "disconnected" states))))
      (should (cmacs-clawtilla--reconnecting-p handle))
      ;; The retry connects and gets no answer; time goes on here.
      (let ((longest 0) (end (+ (float-time) 3)) before)
        (while (< (setq before (float-time)) end)
          (accept-process-output nil 0.02)
          (setq longest (max longest (- (float-time) before))))
        (should (< longest 1)))
      (should (= 1 hellos))
      (should (cmacs-clawtilla--reconnecting-p handle))
      (should-not (cmacs-clawtilla--connected-p handle))
      ;; That attempt fails, and the next one is answered: the
      ;; subscription goes out again and says there is a gap.
      (setq phase 'again states nil)
      (cmacs-clawtilla-tests--hang-up server)
      (should (cmacs-clawtilla-tests--until (lambda () (member "resync" states))))
      (should (member "connected" states))
      (should (cmacs-clawtilla--connected-p handle))
      (should-not (cmacs-clawtilla--reconnecting-p handle))
      ;; Disconnecting ends the trying.
      (cmacs-clawtilla-tests--hang-up server)
      (should (cmacs-clawtilla-tests--until
               (lambda () (cmacs-clawtilla--reconnecting-p handle))))
      (cmacs-clawtilla--disconnect handle)
      (should-not (cmacs-clawtilla--reconnecting-p handle))
      (setq hellos 0)
      (cmacs-clawtilla-tests--until #'ignore 1.5)
      (should (= 0 hellos)))))

(defconst cmacs-clawtilla-tests--prompts
  '(read-string completing-read read-passwd y-or-n-p yes-or-no-p read-number
    read-file-name read-directory-name read-char read-char-choice
    read-from-minibuffer completing-read-multiple read-multiple-choice
    cmacs-clawtilla-read-agent cmacs-clawtilla-read-connection)
  "What asks the person something.")

(defun cmacs-clawtilla-tests--prompts-in-replies (form in-reply)
  "Return the prompts FORM makes while a reply is delivered.
IN-REPLY non-nil says that FORM itself runs then."
  (when (consp form)
    (cond
     ((memq (car form) '(quote interactive run-at-time run-with-timer
                         cmacs-clawtilla-ask-later))
      nil)
     ((and in-reply (memq (car form) cmacs-clawtilla-tests--prompts))
      (list (car form)))
     (t
      (let* ((asks (and (symbolp (car form))
                        (string-match-p
                         "request\\|with-reply\\|page-send\\|--sessions\\|-frame\\'"
                         (symbol-name (car form)))))
             (with-reply (eq (car form) 'cmacs-clawtilla-with-reply))
             (rest form) found)
        (while (consp rest)
          (setq found
                (append found
                        (cmacs-clawtilla-tests--prompts-in-replies
                         (car rest)
                         (or in-reply with-reply
                             (and asks (memq (car-safe (car rest))
                                             '(lambda function)))))))
          (setq rest (cdr rest)))
        found)))))

(ert-deftest cmacs-clawtilla-no-reply-asks-anything ()
  "No reply callback prompts: a prompt there is an error, and nothing else.
Source guard over every file of the client."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (let ((dir (file-name-directory
              (locate-library "cmacs-clawtilla.el" t))) bad)
    (dolist (file (directory-files dir t "\\`cmacs-clawtilla.*\\.el\\'"))
      (with-temp-buffer
        (insert-file-contents file)
        (condition-case nil
            (while t
              (let* ((form (read (current-buffer)))
                     (found (cmacs-clawtilla-tests--prompts-in-replies form nil)))
                (when found (push (cons (nth 1 form) found) bad))))
          (end-of-file nil))))
    (should-not bad)))

(ert-deftest cmacs-clawtilla-asks-after-the-reply ()
  "A command that fetches first can ask, although a reply cannot prompt."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-agent)
  (let ((asked nil) (put nil))
    (cl-letf (((symbol-function 'cmacs-clawtilla-current) (lambda () 'conn))
              ((symbol-function 'cmacs-clawtilla-request)
               (lambda (_conn _kind &optional _payload callback)
                 (let ((inhibit-interaction t))
                   (funcall callback '((computers . (((id . "box"))))) nil))))
              ((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _)
                 (setq asked (if inhibit-interaction 'inhibited 'asked))
                 (caadr choices)))
              ((symbol-function 'cmacs-clawtilla-agent--put)
               (lambda (key value) (setq put (list key value)))))
      (with-temp-buffer
        (cmacs-clawtilla-agent-use-computer)
        (should (cmacs-clawtilla-tests--until (lambda () put)))))
    (should (eq asked 'asked))
    (should (equal put '("computer.use" "box")))))

(defmacro cmacs-clawtilla-tests--fleets (names &rest body)
  "Run BODY with a connection bound to each of NAMES, talking to nobody."
  (declare (indent 1))
  (let ((n 0))
    `(let* (,@(mapcar (lambda (name)
                        `(,name (cmacs-clawtilla--connection-create
                                 :handle ,(+ 900000 (cl-incf n))
                                 :name ,(symbol-name name)
                                 :state 'connected)))
                      names)
            (cmacs-clawtilla-connections (list ,@names))
            (before (buffer-list)))
       (cl-letf (((symbol-function 'cmacs-clawtilla-request) #'ignore)
                 ((symbol-function 'cmacs-clawtilla-request-raw) #'ignore)
                 ((symbol-function 'cmacs-clawtilla-request-both) #'ignore)
                 ((symbol-function 'cmacs-clawtilla-notices-refresh) #'ignore)
                 ((symbol-function 'cmacs-clawtilla-display) #'identity))
         (unwind-protect (progn ,@body)
           (dolist (buffer (buffer-list))
             (unless (memq buffer before)
               (with-current-buffer buffer (setq kill-buffer-hook nil))
               (kill-buffer buffer))))))))

(ert-deftest cmacs-clawtilla-resync-ends-in-connected ()
  "After a gap everything shown is asked for again, and the link is up."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-lql)
  (cmacs-clawtilla-tests--fleets (one two)
    (let* ((heard nil) (asked nil) (cmacs-clawtilla-lql--late nil)
           (cmacs-clawtilla-state-hook
            (list (lambda (_c state) (push state heard))
                  #'cmacs-clawtilla-lql--on-state)))
      (dolist (conn (list one two))
        (with-current-buffer (generate-new-buffer " *claw-gap*")
          (setq-local cmacs-clawtilla-connection conn)
          (setq-local cmacs-clawtilla-refresh-function
                      (lambda () (push conn asked)))))
      (puthash "agent.list" (float-time) cmacs-clawtilla-lql--used)
      (cl-letf (((symbol-function 'run-with-timer) #'ignore))
        (cmacs-clawtilla--on-state (cmacs-clawtilla-connection-handle one)
                                   "resync"))
      (should (equal heard '(resync)))
      (should (eq 'connected (cmacs-clawtilla-connection-state one)))
      (should (equal asked (list one)))
      (should (equal cmacs-clawtilla-lql--late
                     (list (cons one "agent.list"))))
      (should (memq one (cmacs-clawtilla-lql--connections))))))

(ert-deftest cmacs-clawtilla-two-fleets-share-no-buffer ()
  "The same agent in two fleets is two transcripts, two pages, two agents."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-agent)
  (cmacs-clawtilla-tests--fleets (one two)
    (dolist (open (list #'cmacs-clawtilla-chat #'cmacs-clawtilla-agent))
      (let ((a (funcall open one "scout"))
            (b (funcall open two "scout")))
        (should-not (eq a b))
        (should (eq a (funcall open one "scout")))
        (should (eq b (funcall open two "scout")))
        (should (eq one (buffer-local-value 'cmacs-clawtilla-connection a)))
        (should (eq two (buffer-local-value 'cmacs-clawtilla-connection b)))))
    ;; The same fleet, connected again, goes on in the buffer it had.
    (let ((a (cmacs-clawtilla-chat one "scout"))
          (again (cmacs-clawtilla--connection-create
                  :handle 900009 :name "one" :state 'connected)))
      (setq cmacs-clawtilla-connections (list again two))
      (should (eq a (cmacs-clawtilla-chat again "scout"))))))

(ert-deftest cmacs-clawtilla-compose-goes-on-with-what-is-written ()
  "Asking for the compose buffer again does not empty it."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (cmacs-clawtilla-tests--fleets (one two)
    (cl-letf (((symbol-function 'cmacs-clawtilla-chat--draft)
               (lambda (&rest _) "old draft"))
              ((symbol-function 'display-buffer-below-selected) #'ignore))
      (let* ((chat (cmacs-clawtilla-chat one "scout"))
             (other (cmacs-clawtilla-chat two "scout"))
             (compose (with-current-buffer chat (cmacs-clawtilla-chat-compose))))
        (with-current-buffer compose
          (should (equal "old draft" (buffer-string)))
          (erase-buffer)
          (insert "not sent yet"))
        (should (eq compose (with-current-buffer chat
                              (cmacs-clawtilla-chat-compose))))
        (with-current-buffer compose
          (should (equal "not sent yet" (buffer-string))))
        ;; The other fleet's conversation writes somewhere else.
        (should-not (eq compose (with-current-buffer other
                                  (cmacs-clawtilla-chat-compose))))
        (with-current-buffer compose
          (should (equal "not sent yet" (buffer-string))))))))

(ert-deftest cmacs-clawtilla-chat-command-asks-which-agent ()
  "\\[cmacs-clawtilla-chat] asks, and does not open a chat with nobody."
  (skip-unless (cmacs-clawtilla-tests--available-p))
  (require 'cmacs-clawtilla-agent)
  (cmacs-clawtilla-tests--fleets (one)
    (cl-letf (((symbol-function 'cmacs-clawtilla-read-agent)
               (lambda (&rest _) "scout")))
      (should (equal "*clawtilla: scout*"
                     (buffer-name (call-interactively #'cmacs-clawtilla-chat))))
      (should (equal "*clawtilla agent: scout*"
                     (buffer-name (call-interactively
                                   #'cmacs-clawtilla-agent)))))))

(ert-deftest cmacs-clawtilla-office-follows-the-link ()
  "An office opened again over a new link is attached to that one."
  (skip-unless (and (cmacs-clawtilla-tests--available-p)
                    (fboundp 'cmacs-clawtilla-office--attach)))
  (require 'cmacs-clawtilla-office-view)
  (cmacs-clawtilla-tests--fleets (one)
    (let ((attached nil))
      (cl-letf (((symbol-function 'cmacs-clawtilla-office-attached-p)
                 (lambda (&rest _) (and attached t)))
                ((symbol-function 'cmacs-clawtilla-office--attach)
                 (lambda (_buffer handle &rest _) (push handle attached)))
                ((symbol-function 'cmacs-clawtilla-office-view-mode) #'ignore)
                ((symbol-function 'cmacs-clawtilla-office--set-adapter-directory)
                 #'ignore)
                ((symbol-function 'cmacs-clawtilla-office--set) #'ignore)
                ((symbol-function 'cmacs-libregnum-set-animated) #'ignore)
                ((symbol-function 'run-at-time) #'ignore))
        (cmacs-clawtilla-office-view--open one)
        (cmacs-clawtilla-office-view--open one)
        (should (= 1 (length attached)))
        (let ((again (cmacs-clawtilla--connection-create
                      :handle 900008 :name "one" :state 'connected)))
          (setq cmacs-clawtilla-connections (list again))
          (cmacs-clawtilla-office-view--open again))
        (should (equal attached '(900008 900001)))))))

(provide 'cmacs-clawtilla-tests)

;;; cmacs-clawtilla-tests.el ends here
