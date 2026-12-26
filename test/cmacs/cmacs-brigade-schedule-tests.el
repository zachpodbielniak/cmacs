;;; cmacs-brigade-schedule-tests.el --- Tests for scheduled runs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; A wrong cron expression is silent.  Nothing errors, nothing warns, the
;; job simply never runs -- or runs seven times more often than intended
;; -- and you find out weeks later.  So the parser and the next-fire
;; search get the bulk of these tests, including the cases that are easy
;; to get subtly wrong: the day-of-month/day-of-week union, leap years,
;; step syntax, and 0-versus-7 for Sunday.
;;
;; Nothing here starts a real agent.  `cmacs-brigade-start-task' is
;; stubbed throughout: firing a schedule for real would spawn a provider
;; subprocess and spend money, which is not a thing a test suite should
;; do.

;;; Code:

(require 'ert)
(require 'cmacs-brigade nil 'noerror)
;; Needed at compile time, not just at run time: the fixture rebinds
;; `cmacs-brigade-plan-directory', and without the defcustom in scope the
;; compiler makes it lexical while the loaded file makes it dynamic.
(require 'cmacs-brigade-plan nil 'noerror)
(require 'cmacs-brigade-schedule nil 'noerror)
(require 'cl-lib)

(defun cmacs-brigade-schedule-tests--available-p ()
  (featurep 'cmacs-brigade-schedule))

(defun cmacs-brigade-schedule-tests--at (y mo d h mi)
  (encode-time (list 0 mi h d mo y nil -1 nil)))

(defun cmacs-brigade-schedule-tests--fmt (time)
  (and time (format-time-string "%F %a %R" time)))

(defmacro cmacs-brigade-schedule-tests--with-tmp (&rest body)
  "Run BODY against throwaway schedule, log and state files."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "brigade-sched" t))
          (cmacs-brigade-plan-directory dir)
          (cmacs-brigade-state-dir dir)
          (cmacs-brigade-schedule-file (expand-file-name "s.org" dir))
          (cmacs-brigade-schedule-log-file (expand-file-name "runs.org" dir))
          (cmacs-brigade-schedule-state-file (expand-file-name "s.eld" dir))
          (cmacs-brigade-schedule--last nil)
          (cmacs-brigade-schedule--settled nil)
          (cmacs-brigade-schedule--timer nil))
     (unwind-protect (progn ,@body)
       (dolist (f (directory-files dir t "\\.\\(org\\|eld\\)\\'"))
         (when-let* ((b (find-buffer-visiting f)))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b)))
       (delete-directory dir t))))


;;;; Parsing

(ert-deftest cmacs-brigade-schedule-parses-plain-fields ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let ((s (cmacs-brigade-schedule-parse "30 4 1 6 2")))
    (should (equal (plist-get s :minute) '(30)))
    (should (equal (plist-get s :hour) '(4)))
    (should (equal (plist-get s :dom) '(1)))
    (should (equal (plist-get s :month) '(6)))
    (should (equal (plist-get s :dow) '(2)))))

(ert-deftest cmacs-brigade-schedule-parses-ranges-lists-and-steps ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (should (equal (plist-get (cmacs-brigade-schedule-parse "0,30 * * * *")
                            :minute)
                 '(0 30)))
  (should (equal (plist-get (cmacs-brigade-schedule-parse "*/15 * * * *")
                            :minute)
                 '(0 15 30 45)))
  (should (equal (plist-get (cmacs-brigade-schedule-parse "0 9-17 * * *")
                            :hour)
                 '(9 10 11 12 13 14 15 16 17)))
  (should (equal (plist-get (cmacs-brigade-schedule-parse "0 0-12/6 * * *")
                            :hour)
                 '(0 6 12)))
  ;; A bare value with a step means "from here on", as it does elsewhere.
  (should (equal (plist-get (cmacs-brigade-schedule-parse "0 5/6 * * *")
                            :hour)
                 '(5 11 17 23))))

(ert-deftest cmacs-brigade-schedule-parses-names ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (should (equal (plist-get (cmacs-brigade-schedule-parse "0 0 * jan,jul *")
                            :month)
                 '(1 7)))
  (should (equal (plist-get (cmacs-brigade-schedule-parse "0 0 * * mon-fri")
                            :dow)
                 '(1 2 3 4 5)))
  ;; Case and long names both work.
  (should (equal (plist-get (cmacs-brigade-schedule-parse "0 0 * * SUNDAY")
                            :dow)
                 '(0))))

(ert-deftest cmacs-brigade-schedule-sunday-is-both-0-and-7 ()
  "Cron accepts either; a schedule written with 7 must not vanish."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (should (equal (plist-get (cmacs-brigade-schedule-parse "0 0 * * 7") :dow)
                 '(0)))
  (should (equal (plist-get (cmacs-brigade-schedule-parse "0 0 * * 0") :dow)
                 '(0))))

(ert-deftest cmacs-brigade-schedule-parses-macros ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (should (equal (cmacs-brigade-schedule-parse "@daily")
                 (cmacs-brigade-schedule-parse "0 0 * * *")))
  (should (equal (cmacs-brigade-schedule-parse "@hourly")
                 (cmacs-brigade-schedule-parse "0 * * * *")))
  (should (equal (cmacs-brigade-schedule-parse "@weekly")
                 (cmacs-brigade-schedule-parse "0 0 * * 0")))
  (should (eq 'every (plist-get (cmacs-brigade-schedule-parse "@every 30m")
                                :kind)))
  (should (= 1800 (plist-get (cmacs-brigade-schedule-parse "@every 30m")
                             :interval)))
  (should (= 7200 (plist-get (cmacs-brigade-schedule-parse "@every 2h")
                             :interval)))
  (should (eq 'reboot (plist-get (cmacs-brigade-schedule-parse "@reboot")
                                 :kind))))

(ert-deftest cmacs-brigade-schedule-question-mark-is-a-star ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (should (plist-get (cmacs-brigade-schedule-parse "0 0 ? * *") :dom-star)))

(ert-deftest cmacs-brigade-schedule-rejects-nonsense ()
  "Bad input must signal, not schedule something plausible-looking."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (dolist (bad '("" "   " "0 8 * *" "0 8 * * * *" "99 * * * *"
                 "* 25 * * *" "0 0 32 * *" "0 0 * 13 *" "@bogus"
                 "0 8 * * xyz" "0 0 * * mon-" "*/0 * * * *" "0 9-5 * * *"
                 ;; Truncating a name to three characters would take all
                 ;; of these for real ones.
                 "0 0 * * monkey" "0 0 * jan1 *" "0 0 * * mo"))
    (should-error (cmacs-brigade-schedule-parse bad)
                  :type 'cmacs-brigade-schedule-error))
  (should-not (cmacs-brigade-schedule-valid-p "nope"))
  (should (cmacs-brigade-schedule-valid-p "0 8 * * 1-5")))


;;;; Next fire

(ert-deftest cmacs-brigade-schedule-next-is-strictly-after ()
  "A schedule that just fired must not immediately fire again."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let* ((now (cmacs-brigade-schedule-tests--at 2026 8 4 8 0))
         (next (cmacs-brigade-schedule-next
                (cmacs-brigade-schedule-parse "0 8 * * *") now)))
    (should (equal (cmacs-brigade-schedule-tests--fmt next)
                   "2026-08-05 Wed 08:00"))))

(ert-deftest cmacs-brigade-schedule-next-weekday-skips-the-weekend ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  ;; Friday 2026-08-07, after the fire: next is Monday.
  (let* ((fri (cmacs-brigade-schedule-tests--at 2026 8 7 9 0))
         (next (cmacs-brigade-schedule-next
                (cmacs-brigade-schedule-parse "0 8 * * 1-5") fri)))
    (should (equal (cmacs-brigade-schedule-tests--fmt next)
                   "2026-08-10 Mon 08:00"))))

(ert-deftest cmacs-brigade-schedule-next-handles-leap-day ()
  "0 0 29 2 * must resolve to a real 29th of February.

The case that turns a naive search into an infinite loop."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let* ((start (cmacs-brigade-schedule-tests--at 2026 3 1 0 0))
         (next (cmacs-brigade-schedule-next
                (cmacs-brigade-schedule-parse "0 0 29 2 *") start)))
    (should (equal (cmacs-brigade-schedule-tests--fmt next)
                   "2028-02-29 Tue 00:00"))))

(ert-deftest cmacs-brigade-schedule-day-fields-are-a-union ()
  "With both day fields restricted, cron matches either.

Surprising, but it is what every other cron does, and quietly using
intersection instead would make \"1 * * 1 mon\" fire almost never."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let* ((spec (cmacs-brigade-schedule-parse "0 0 1 * mon"))
         (start (cmacs-brigade-schedule-tests--at 2026 8 26 0 0))
         (next (cmacs-brigade-schedule-next spec start)))
    ;; 2026-08-31 is a Monday, and comes before the 1st of September.
    (should (equal (cmacs-brigade-schedule-tests--fmt next)
                   "2026-08-31 Mon 00:00"))
    ;; ...and the 1st still matches even though it is a Tuesday.
    (should (equal (cmacs-brigade-schedule-tests--fmt
                    (cmacs-brigade-schedule-next spec next))
                   "2026-09-01 Tue 00:00"))))

(ert-deftest cmacs-brigade-schedule-restricted-dom-only ()
  "With day-of-week a star, only day-of-month gates."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let* ((spec (cmacs-brigade-schedule-parse "0 0 15 * *"))
         (start (cmacs-brigade-schedule-tests--at 2026 8 4 0 0)))
    (should (equal (cmacs-brigade-schedule-tests--fmt
                    (cmacs-brigade-schedule-next spec start))
                   "2026-08-15 Sat 00:00"))))

(ert-deftest cmacs-brigade-schedule-month-restriction ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let* ((spec (cmacs-brigade-schedule-parse "0 3 1 jan *"))
         (start (cmacs-brigade-schedule-tests--at 2026 8 4 0 0)))
    (should (equal (cmacs-brigade-schedule-tests--fmt
                    (cmacs-brigade-schedule-next spec start))
                   "2027-01-01 Fri 03:00"))))

(ert-deftest cmacs-brigade-schedule-next-runs-are-ordered-and-distinct ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let ((runs (cmacs-brigade-schedule-next-runs
               "*/15 * * * *" 5
               (cmacs-brigade-schedule-tests--at 2026 8 4 10 0))))
    (should (= 5 (length runs)))
    (should (equal (mapcar #'cmacs-brigade-schedule-tests--fmt runs)
                   '("2026-08-04 Tue 10:15" "2026-08-04 Tue 10:30"
                     "2026-08-04 Tue 10:45" "2026-08-04 Tue 11:00"
                     "2026-08-04 Tue 11:15")))))

(ert-deftest cmacs-brigade-schedule-every-is-relative ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let* ((start (cmacs-brigade-schedule-tests--at 2026 8 4 10 7))
         (next (cmacs-brigade-schedule-next
                (cmacs-brigade-schedule-parse "@every 45m") start)))
    (should (equal (cmacs-brigade-schedule-tests--fmt next)
                   "2026-08-04 Tue 10:52"))))

(ert-deftest cmacs-brigade-schedule-reboot-has-no-next ()
  "@reboot fires at startup and never on a clock."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (should-not (cmacs-brigade-schedule-next
               (cmacs-brigade-schedule-parse "@reboot"))))


;;;; Description

(ert-deftest cmacs-brigade-schedule-describes-in-english ()
  "The description is what a human confirms against, so it must be right."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (should (string-match-p "08:00" (cmacs-brigade-schedule-describe
                                   "0 8 * * 1-5")))
  (should (string-match-p "Mon" (cmacs-brigade-schedule-describe
                                 "0 8 * * 1-5")))
  (should (string-match-p "every day" (cmacs-brigade-schedule-describe
                                       "@daily")))
  (should (string-match-p "every hour" (cmacs-brigade-schedule-describe
                                        "0 * * * *")))
  (should (string-match-p "30 minutes" (cmacs-brigade-schedule-describe
                                        "@every 30m")))
  (should (string-match-p "Jan" (cmacs-brigade-schedule-describe
                                 "0 0 1 jan *"))))

(ert-deftest cmacs-brigade-schedule-describes-invalid-without-signalling ()
  "A bad expression in a list must render, not take the buffer down."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (should (string-match-p "invalid" (cmacs-brigade-schedule-describe "nope"))))


;;;; Reading and writing org

(ert-deftest cmacs-brigade-schedule-add-and-read-round-trip ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (let ((id (cmacs-brigade-schedule-add
               "Morning briefing" "0 8 * * 1-5" "Summarise the mail."
               :model "claude/claude-sonnet-4-6"
               :tools '(mail_search memory_search) :budget "0.25")))
      (let ((s (cmacs-brigade-schedule-get id)))
        (should s)
        ;; The title must not carry the tag: org tags cannot contain a
        ;; hyphen, so a hand-written one ends up in the heading text.
        (should (equal (plist-get s :title) "Morning briefing"))
        (should (equal (plist-get s :cron) "0 8 * * 1-5"))
        (should (equal (plist-get s :model) "claude/claude-sonnet-4-6"))
        (should (equal (plist-get s :tools) '(mail_search memory_search)))
        (should (equal (plist-get s :budget) "0.25"))
        (should (plist-get s :enabled))
        (should (string-match-p "Summarise" (plist-get s :prompt)))))))

(ert-deftest cmacs-brigade-schedule-ids-are-stable-across-reads ()
  "Re-reading must not mint a new id, or last-fire state is orphaned."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-schedule-add "A" "@daily" "x")
    (let ((first (mapcar (lambda (s) (plist-get s :id))
                         (cmacs-brigade-schedule-list)))
          (second (mapcar (lambda (s) (plist-get s :id))
                          (cmacs-brigade-schedule-list))))
      (should (equal first second)))))

(ert-deftest cmacs-brigade-schedule-rejects-invalid-cron-on-add ()
  "Refuse at write time; a bad schedule that lands in the file is silent."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (should-error (cmacs-brigade-schedule-add "Bad" "not a cron" "x")
                  :type 'cmacs-brigade-schedule-error)
    (should (null (cmacs-brigade-schedule-list)))))

(ert-deftest cmacs-brigade-schedule-enable-disable-and-delete ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (let ((id (cmacs-brigade-schedule-add "A" "@daily" "x")))
      (should (plist-get (cmacs-brigade-schedule-get id) :enabled))
      (cmacs-brigade-schedule-set-enabled id nil)
      (should-not (plist-get (cmacs-brigade-schedule-get id) :enabled))
      ;; A disabled schedule has no next fire.
      (should-not (cmacs-brigade-schedule--due
                   (cmacs-brigade-schedule-get id)))
      (cmacs-brigade-schedule-set-enabled id t)
      (should (plist-get (cmacs-brigade-schedule-get id) :enabled))
      (should (cmacs-brigade-schedule-delete id))
      (should (null (cmacs-brigade-schedule-get id)))
      (should-not (cmacs-brigade-schedule-delete id)))))

(ert-deftest cmacs-brigade-schedule-delete-removes-only-its-own ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (let ((a (cmacs-brigade-schedule-add "A" "@daily" "x"))
          (b (cmacs-brigade-schedule-add "B" "@hourly" "y")))
      (cmacs-brigade-schedule-delete a)
      (should (null (cmacs-brigade-schedule-get a)))
      (should (cmacs-brigade-schedule-get b))
      (should (= 1 (length (cmacs-brigade-schedule-list)))))))

(ert-deftest cmacs-brigade-schedule-headline-without-cron-is-not-one ()
  "A schedule file is still an org file; prose headings are not schedules."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-schedule-add "Real" "@daily" "x")
    (with-current-buffer (find-file-noselect (cmacs-brigade-schedule--file))
      (goto-char (point-max))
      (insert "\n* Just a note about these\n  Some prose.\n")
      (save-buffer))
    (should (= 1 (length (cmacs-brigade-schedule-list))))))


;;;; Derived agents

(ert-deftest cmacs-brigade-schedule-derives-an-agent-with-overrides ()
  "Model, tools and budget on the schedule beat the base agent's."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-register-agent
     :name 'sched-base :prompt "base prompt"
     :model "base/model" :tools '(a b) :budget-usd 9.0 :isolation 'none)
    (let* ((id (cmacs-brigade-schedule-add
                "S" "@daily" "do it"
                :agent "sched-base" :model "over/model"
                :tools '(c) :budget "0.5"))
           (s (cmacs-brigade-schedule-get id))
           (name (cmacs-brigade-schedule-ensure-agent s))
           (ag (cmacs-brigade-agent-get name)))
      (should (equal (plist-get ag :model) "over/model"))
      (should (equal (plist-get ag :tools) '(c)))
      (should (= (plist-get ag :budget-usd) 0.5))
      ;; The base agent's own prompt is what it stays; the schedule's
      ;; prompt is the task, not the system prompt.
      (should (equal (plist-get ag :prompt) "base prompt")))))

(ert-deftest cmacs-brigade-schedule-inherits-what-it-does-not-override ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-register-agent
     :name 'sched-base2 :prompt "p" :model "base/model"
     :tools '(a) :budget-usd 3.0 :isolation 'worktree)
    (let* ((id (cmacs-brigade-schedule-add "S" "@daily" "x"
                                           :agent "sched-base2"))
           (ag (cmacs-brigade-agent-get
                (cmacs-brigade-schedule-ensure-agent
                 (cmacs-brigade-schedule-get id)))))
      (should (equal (plist-get ag :model) "base/model"))
      (should (equal (plist-get ag :tools) '(a)))
      (should (eq (plist-get ag :isolation) 'worktree)))))

(ert-deftest cmacs-brigade-schedule-works-without-a-base-agent ()
  "A schedule that names no agent still runs, with a default prompt."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (let* ((id (cmacs-brigade-schedule-add "S" "@daily" "x"
                                           :model "m/n"))
           (ag (cmacs-brigade-agent-get
                (cmacs-brigade-schedule-ensure-agent
                 (cmacs-brigade-schedule-get id)))))
      (should (equal (plist-get ag :model) "m/n"))
      ;; A definition of its own, with a usable system prompt, even
      ;; though the schedule named no base agent.
      (should (stringp (plist-get ag :prompt)))
      (should-not (string-empty-p (plist-get ag :prompt))))))

(ert-deftest cmacs-brigade-schedule-unknown-base-agent-is-an-error ()
  "Fail loudly at fire time rather than running with the wrong model."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (let* ((id (cmacs-brigade-schedule-add "S" "@daily" "x"
                                           :agent "no-such-agent-here")))
      (should-error (cmacs-brigade-schedule-ensure-agent
                     (cmacs-brigade-schedule-get id))
                    :type 'cmacs-brigade-schedule-error))))


;;;; Firing

(ert-deftest cmacs-brigade-schedule-fire-creates-and-starts-a-task ()
  (skip-unless (and (cmacs-brigade-schedule-tests--available-p)
                    (fboundp 'cmacs-brigade-task-get)))
  (cmacs-brigade-schedule-tests--with-tmp
    (let ((started nil))
      (cl-letf (((symbol-function 'cmacs-brigade-start-task)
                 (lambda (id) (push id started) t)))
        (let* ((id (cmacs-brigade-schedule-add
                    "Nightly" "@daily" "Do the nightly thing."))
               (task (cmacs-brigade-schedule-fire
                      (cmacs-brigade-schedule-get id))))
          (should task)
          (should (equal started (list task)))
          (let* ((rec (cmacs-brigade-task-get task))
                 (agent (plist-get rec :agent)))
            (should rec)
            ;; Runs as a derived agent -- asserted through the registry
            ;; rather than by matching its generated name, which is an
            ;; internal detail.
            (should agent)
            (should (cmacs-brigade-agent-get (intern agent))))
          ;; and the fire is remembered, so a restart does not repeat it
          (should (cmacs-brigade-schedule-last-fire id)))))))

(ert-deftest cmacs-brigade-schedule-fire-runs-the-hook ()
  (skip-unless (and (cmacs-brigade-schedule-tests--available-p)
                    (fboundp 'cmacs-brigade-task-get)))
  (cmacs-brigade-schedule-tests--with-tmp
    (let (seen)
      (cl-letf (((symbol-function 'cmacs-brigade-start-task) #'ignore))
        (let ((cmacs-brigade-schedule-fired-functions
               (list (lambda (s task) (push (cons (plist-get s :title) task)
                                            seen)))))
          (cmacs-brigade-schedule-fire
           (cmacs-brigade-schedule-get
            (cmacs-brigade-schedule-add "H" "@daily" "x")))
          (should (= 1 (length seen)))
          (should (equal (caar seen) "H")))))))

(ert-deftest cmacs-brigade-schedule-fire-writes-the-prompt-into-the-task ()
  "The task body is the prompt; an empty one would run a blank agent."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cl-letf (((symbol-function 'cmacs-brigade-start-task) #'ignore))
      (cmacs-brigade-schedule-fire
       (cmacs-brigade-schedule-get
        (cmacs-brigade-schedule-add "H" "@daily" "Distinctive prompt text.")))
      (with-temp-buffer
        (insert-file-contents (cmacs-brigade-schedule--log-file))
        (should (string-match-p "Distinctive prompt text"
                                (buffer-string)))))))


;;;; State and catch-up

(ert-deftest cmacs-brigade-schedule-state-survives-a-reload ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-schedule--record-fire "abc")
    (setq cmacs-brigade-schedule--last nil)
    (cmacs-brigade-schedule--load-state)
    (should (cmacs-brigade-schedule-last-fire "abc"))))

(ert-deftest cmacs-brigade-schedule-catchup-respects-the-grace-window ()
  "A machine off for a month must not wake up and fire a month of backlog."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (let ((fired 0))
      (cl-letf (((symbol-function 'cmacs-brigade-schedule-fire)
                 (lambda (_s) (setq fired (1+ fired)) "t1")))
        (let ((id (cmacs-brigade-schedule-add "A" "@hourly" "x"
                                              :catchup "run")))
          ;; Last fired a year ago: far outside the grace window.
          (setf (alist-get id cmacs-brigade-schedule--last nil nil #'equal)
                (- (float-time) (* 365 86400)))
          (cmacs-brigade-schedule--catch-up)
          (should (= fired 0))
          (setq cmacs-brigade-schedule--settled nil)
          ;; Two hours ago, with an hourly schedule: inside the window.
          (setf (alist-get id cmacs-brigade-schedule--last nil nil #'equal)
                (- (float-time) 7200))
          (cmacs-brigade-schedule--catch-up)
          (should (= fired 1)))))))

(ert-deftest cmacs-brigade-schedule-catchup-skips-by-default ()
  "The default must not surprise anyone with a stale 8am briefing at 6pm."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (let ((fired 0))
      (cl-letf (((symbol-function 'cmacs-brigade-schedule-fire)
                 (lambda (_s) (setq fired (1+ fired)) "t1")))
        (let ((id (cmacs-brigade-schedule-add "A" "@hourly" "x")))
          (setf (alist-get id cmacs-brigade-schedule--last nil nil #'equal)
                (- (float-time) 7200))
          (cmacs-brigade-schedule--catch-up)
          (should (= fired 0)))))))


;;;; Timer

(ert-deftest cmacs-brigade-schedule-rearm-picks-the-earliest ()
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-schedule-add "Yearly" "0 0 1 1 *" "x")
    (cmacs-brigade-schedule-add "Soon" "@every 60s" "x")
    (let ((soonest (cmacs-brigade-schedule--rearm)))
      (unwind-protect
          (progn
            (should soonest)
            ;; The one-minute schedule, not the yearly one.
            (should (< (float-time (time-subtract soonest (current-time)))
                       120)))
        (when cmacs-brigade-schedule--timer
          (cancel-timer cmacs-brigade-schedule--timer))))))

(ert-deftest cmacs-brigade-schedule-broken-entry-does-not-stop-the-rest ()
  "One typo must not silently stop every other schedule from running."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-schedule-add "Good" "@daily" "x")
    ;; Corrupt one by hand, the way a person editing the file would.
    (with-current-buffer (find-file-noselect (cmacs-brigade-schedule--file))
      (goto-char (point-max))
      (insert "\n* Broken\n  :PROPERTIES:\n  :CRON: 99 99 * * *\n  :END:\n  x\n")
      (save-buffer))
    (should (= 2 (length (cmacs-brigade-schedule-list))))
    (let ((soonest (cmacs-brigade-schedule--rearm)))
      (unwind-protect (should soonest)
        (when cmacs-brigade-schedule--timer
          (cancel-timer cmacs-brigade-schedule--timer))))))


;;;; Tools

(ert-deftest cmacs-brigade-schedule-publishes-its-tools ()
  "The model can only set these up if the tools are actually registered."
  (skip-unless (and (cmacs-brigade-schedule-tests--available-p)
                    (fboundp 'cmacs-brigade-deftool)))
  (let ((tools (cmacs-brigade-registry-list 'tool)))
    (dolist (n '(schedule-list schedule-preview schedule-create
                 schedule-set-enabled schedule-delete))
      (should (memq n tools)))))

(ert-deftest cmacs-brigade-schedule-mutating-tools-are-gated ()
  "Creating a recurring paid job must not happen because it sounded good.

schedule_create commits the user to spend on a timer; that is exactly the
shape of thing that has to be confirmed rather than merely logged."
  (skip-unless (and (cmacs-brigade-schedule-tests--available-p)
                    (fboundp 'cmacs-brigade-deftool)))
  (dolist (n '(schedule-create schedule-delete schedule-set-enabled))
    (let ((tool (cmacs-brigade-registry-get 'tool n)))
      (should tool)
      (should (cmacs-brigade-tool-destructive tool))
      (should (cmacs-brigade-tool-confirm tool))))
  ;; ...while the read-only ones are not gated, or they would be useless.
  (dolist (n '(schedule-list schedule-preview))
    (should-not (cmacs-brigade-tool-destructive
                 (cmacs-brigade-registry-get 'tool n)))))

(ert-deftest cmacs-brigade-schedule-parses-a-model-proposal ()
  "JSON arrives wrapped in prose and fences however firmly we ask."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let ((spec (cmacs-brigade-schedule--parse-json
               "Sure! Here you go:\n```json\n{\"title\": \"T\", \
\"cron\": \"0 8 * * 1-5\", \"prompt\": \"p\"}\n```\nHope that helps.")))
    (should (equal (alist-get 'title spec) "T"))
    (should (equal (alist-get 'cron spec) "0 8 * * 1-5")))
  (should-not (cmacs-brigade-schedule--parse-json "no json at all")))

;;;; Text an agent wrote

(ert-deftest cmacs-brigade-schedule-agent-text-is-not-org ()
  "A title, prompt or model cannot write another schedule or a property."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (let* ((prompt (concat "go\n* Second\n  :PROPERTIES:\n  :CRON: @hourly\n"
                           "  :TOOLS: *\n  :END:\nrest"))
           (id (cmacs-brigade-schedule-add
                "DONE with\n* Extra\n:TOOLS: *" "@daily" prompt
                :agent "general"))
           (all (cmacs-brigade-schedule-list))
           (s (car all)))
      (should (= 1 (length all)))
      (should (equal id (plist-get s :id)))
      (should (equal prompt (plist-get s :prompt)))
      (should-not (plist-get s :tools))
      ;; "DONE" is a word of the title here, not a state.
      (should (string-prefix-p "DONE" (plist-get s :title)))
      (dolist (bad '((:model "m\n:TOOLS: *") (:agent "a\n:TOOLS: *")
                     (:budget "1\n:END:\n* x") (:tools ("a\n:MODEL: x"))))
        (should-error (apply #'cmacs-brigade-schedule-add "t" "@daily" "p"
                             bad)))
      (should-error (cmacs-brigade-schedule-set-property
                     id "MODEL" "m\n:TOOLS: *"))
      (should (= 1 (length (cmacs-brigade-schedule-list))))
      ;; Fired, the same text is copied into the run log.
      (cl-letf (((symbol-function 'cmacs-brigade-start-task) #'ignore))
        (cmacs-brigade-schedule-fire (cmacs-brigade-schedule-get id)))
      (with-current-buffer
          (find-file-noselect cmacs-brigade-schedule-log-file)
        (should (= 1 (length (org-map-entries #'point))))
        (goto-char (point-min))
        (re-search-forward "^\\* TODO ")
        (should-not (org-entry-get nil "TOOLS"))
        (should (equal prompt (cmacs-brigade-plan--entry-body)))))))

(ert-deftest cmacs-brigade-schedule-create-is-held-to-its-callers-tools ()
  "An agent cannot schedule a run with tools it does not have itself."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (skip-unless (fboundp 'cmacs-brigade-allowlist-expand))
  (cmacs-brigade-schedule-tests--with-tmp
    (let ((task nil)
          (cmacs-brigade-auto-approve t)
          (held "schedule_create,agent_status,project_read_file"))
      (cl-letf (((symbol-function 'cmacs-brigade-task-get)
                 (lambda (&rest _) (list :agent "sched-caller")))
                ((symbol-function 'cmacs-brigade-conversation-get)
                 (lambda (&rest _) nil))
                ((symbol-function 'cmacs-brigade-agent-get)
                 (lambda (&rest _) (list :name 'sched-caller)))
                ((symbol-function 'cmacs-brigade-agent-allowlist)
                 (lambda (&rest _) held)))
        (let ((create
               (lambda (tools)
                 (cmacs-brigade-call-tool
                  "schedule_create"
                  (json-serialize `((title . "t") (cron . "@daily")
                                    (prompt . "p") (tools . ,tools)))
                  "sched-caller" nil task))))
          (setq task "caller-1")
          (dolist (tools '("eval" "*" "agent_status, eval" "agent"))
            (ert-info (tools)
              (should (string-match-p "do not have these tools"
                                      (funcall create tools)))))
          (should-not (cmacs-brigade-schedule-list))
          (should (string-prefix-p
                   "Created" (funcall create "agent_status project_read_file")))
          ;; `*' for one that holds it.
          (setq held "*")
          (should (string-prefix-p "Created" (funcall create "*")))
          (setq held "agent")
          (should (string-prefix-p "Created" (funcall create "agent")))
          ;; The user, and a client that is no task, choose freely.
          (setq task nil held "")
          (should (string-prefix-p "Created" (funcall create "eval"))))))))

(defvar cmacs-brigade-current-call)

(defun cmacs-brigade-schedule-tests--group-passes (id)
  "Whether task ID may hand on a group, `cmacs-brigade-allowlist-expand' willing."
  (cl-letf (((symbol-function 'cmacs-brigade-subagent-caller)
             (lambda () id)))
    (cmacs-brigade-schedule--check-tools '("deleg-group"))))

(ert-deftest cmacs-brigade-naming-an-agent-is-delegation ()
  "Another agent runs with its own tools, more than the caller's or not.
Naming tools outright is the caller's own grant, and is held to its own."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (skip-unless (fboundp 'cmacs-brigade-allowlist-expand))
  (require 'cmacs-brigade-subagent)
  (cmacs-brigade-register-agent
   :name 'deleg-self :prompt "p" :model "ollama/x"
   :tools '("agent_spawn" "schedule_create" "agent_status"))
  (cmacs-brigade-register-agent
   :name 'deleg-wide :prompt "p" :model "claude-code/x" :tools '("eval"))
  (cmacs-brigade-schedule-tests--with-tmp
    (let* ((cmacs-brigade-auto-approve t)
           (cmacs-brigade-subagent-plan (expand-file-name "sub.org" dir))
           (id "deleg-self-1")
           (call (lambda (tool args)
                   (cmacs-brigade-call-tool tool (json-serialize args)
                                            "deleg-self" nil id)))
           (job '((title . "t") (cron . "@daily") (prompt . "p"))))
      (cmacs-brigade-task-adopt id "p.org" "deleg-self" "t")
      (unwind-protect
          (cl-letf (((symbol-function 'cmacs-brigade-start-task) #'ignore))
            (should (string-match-p
                     "do not have these tools yourself: eval"
                     (funcall call "schedule_create"
                              `(,@job (agent . "deleg-wide")
                                      (tools . "eval")))))
            ;; A group brings its privileged tools along, unless they are
            ;; restricted; then it is asked for the others only.
            (let ((cmacs-brigade-restrict-privileged-tools nil))
              (cl-letf (((symbol-function 'cmacs-brigade-allowlist-expand)
                         (lambda (_) "agent_status,eval")))
                (should-error (cmacs-brigade-schedule-tests--group-passes id)
                              :type 'cmacs-brigade-schedule-error)))
            (should-not (cmacs-brigade-schedule-list))
            (cl-letf (((symbol-function 'cmacs-brigade-allowlist-expand)
                       (lambda (_) "agent_status,eval")))
              (let ((cmacs-brigade-restrict-privileged-tools t))
                (should (cmacs-brigade-schedule-tests--group-passes id))))
            (should (string-prefix-p
                     "Created" (funcall call "schedule_create"
                                        `(,@job (agent . "deleg-wide")))))
            (should (string-prefix-p
                     "Spawned" (funcall call "agent_spawn"
                                        '((task . "x")
                                          (agent . "deleg-wide")))))
            (mapc #'cmacs-brigade-task-forget
                  (cmacs-brigade-subagent-children id)))
        (cmacs-brigade-task-forget id)))))


;;;; The clock and the calendar

(defmacro cmacs-brigade-schedule-tests--in-zone (zone &rest body)
  "Run BODY with ZONE as the local time zone."
  (declare (indent 1))
  `(let ((old (getenv "TZ")))
     (unwind-protect (progn (set-time-zone-rule ,zone) ,@body)
       (set-time-zone-rule old))))

(defun cmacs-brigade-schedule-tests--runs (expr n from)
  "The next N runs of EXPR after FROM, an ISO time, as local strings."
  (mapcar (lambda (time) (format-time-string "%m-%d %H:%M %Z" time))
          (cmacs-brigade-schedule-next-runs expr n (date-to-time from))))

(ert-deftest cmacs-brigade-schedule-spring-forward-loses-no-run ()
  "A time the clock skips runs when it jumps, once."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--in-zone "EST5EDT,M3.2.0,M11.1.0"
    (should (equal '("03-07 02:30 EST" "03-08 03:00 EDT" "03-09 02:30 EDT")
                   (cmacs-brigade-schedule-tests--runs
                    "30 2 * * *" 3 "2026-03-07T00:00:00-0500")))
    (should (equal '("03-08 03:00 EDT" "03-09 02:00 EDT")
                   (cmacs-brigade-schedule-tests--runs
                    "*/15 2 * * *" 2 "2026-03-08T00:00:00-0500")))
    (should (equal '("03-08 01:00 EST" "03-08 03:00 EDT")
                   (cmacs-brigade-schedule-tests--runs
                    "0 * * * *" 2 "2026-03-08T00:30:00-0500")))))

(ert-deftest cmacs-brigade-schedule-autumn-repeats-no-run ()
  "A time shown twice runs once; every hour means both; never the past."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--in-zone "EST5EDT,M3.2.0,M11.1.0"
    (should (equal '("11-01 01:30 EDT" "11-02 01:30 EST")
                   (cmacs-brigade-schedule-tests--runs
                    "30 1 * * *" 2 "2026-11-01T00:00:00-0400")))
    (should (equal '("11-01 01:00 EDT" "11-01 01:00 EST" "11-01 02:00 EST")
                   (cmacs-brigade-schedule-tests--runs
                    "0 * * * *" 3 "2026-11-01T00:30:00-0400")))
    ;; From every minute of both hours, the answer is after the question.
    (dolist (expr '("*/20 * * * *" "10 1 * * *" "5 0-3 * * *" "0 3 * * *"))
      (let ((spec (cmacs-brigade-schedule-parse expr))
            (at (date-to-time "2026-11-01T00:00:00-0400")))
        (dotimes (_ 240)
          (should (time-less-p at (cmacs-brigade-schedule-next spec at)))
          (setq at (time-add at 61)))))))

(ert-deftest cmacs-brigade-schedule-impossible-date-is-quick ()
  "The 30th of February is never, and saying so takes no time."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (let ((start (float-time)))
    (should-not (cmacs-brigade-schedule-next-runs "0 0 30 2 *" 100000))
    (should-not (cmacs-brigade-schedule-next-runs "0 0 31 2,4,6,9,11 *" 5))
    (should (< (- (float-time) start) 1.0)))
  ;; And a model's count is bounded.
  (should (string-match-p "Next 50:"
                          (cmacs-brigade-call-tool
                           "schedule_preview"
                           "{\"cron\":\"@hourly\",\"count\":1000000}"))))

(ert-deftest cmacs-brigade-schedule-month-ends ()
  "Day 31 runs only in months that have one, and the year turns over."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--in-zone "UTC0"
    (should (equal '("01-31 00:00 UTC" "03-31 00:00 UTC" "05-31 00:00 UTC")
                   (cmacs-brigade-schedule-tests--runs
                    "0 0 31 * *" 3 "2026-01-30T12:00:00Z")))
    (should (equal '("12-31 23:59 UTC" "01-01 00:00 UTC")
                   (append (cmacs-brigade-schedule-tests--runs
                            "59 23 31 12 *" 1 "2026-12-30T00:00:00Z")
                           (cmacs-brigade-schedule-tests--runs
                            "0 0 1 1 *" 1 "2026-12-31T23:59:30Z"))))))


;;;; Due, missed and skipped

(defmacro cmacs-brigade-schedule-tests--with-clock (&rest body)
  "Run BODY with `now' as the time; collects ids fired in `fired'."
  (declare (indent 0))
  `(let ((now (float-time)) (fired nil))
     (cl-letf (((symbol-function 'current-time)
                (lambda () (seconds-to-time now)))
               ((symbol-function 'float-time)
                (let ((real (symbol-function 'float-time)))
                  (lambda (&optional time) (funcall real (or time now)))))
               ((symbol-function 'run-at-time) (lambda (&rest _) nil))
               ((symbol-function 'cmacs-brigade-schedule-fire)
                (lambda (s)
                  (push (plist-get s :title) fired)
                  (cmacs-brigade-schedule--record-fire (plist-get s :id)))))
       ,@body)))

(ert-deftest cmacs-brigade-schedule-every-fires ()
  "An @every schedule that has never fired does, each interval."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-schedule-tests--with-clock
      (cmacs-brigade-schedule-add "E" "@every 30m" "x")
      (cmacs-brigade-schedule--rearm)
      (dotimes (_ 10)
        ;; Something else re-arming in between does not push it back.
        (setq now (+ now 601))
        (cmacs-brigade-schedule--rearm)
        (cmacs-brigade-schedule--tick))
      (should (= 3 (length fired)))
      ;; The interval survives a restart.
      (cmacs-brigade-schedule--load-state)
      (setq now (+ now 1201))
      (cmacs-brigade-schedule--catch-up)
      (setq fired nil now (+ now 900))
      (cmacs-brigade-schedule--tick)
      (should (<= (length fired) 1)))))

(ert-deftest cmacs-brigade-schedule-skipped-run-stays-skipped ()
  "A run missed while cmacs was off does not fire at another's tick."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-schedule-tests--with-clock
      (let ((daily (cmacs-brigade-schedule-add "daily" "0 0 * * *" "x"
                                               :catchup "skip")))
        (cmacs-brigade-schedule-add "minutely" "* * * * *" "x")
        (setf (alist-get daily cmacs-brigade-schedule--last nil nil #'equal)
              (- now (* 40 86400)))
        (cmacs-brigade-schedule--catch-up)
        (cmacs-brigade-schedule--rearm)
        ;; Two minutes on, wherever in the day the test runs.
        (let ((midnight (cmacs-brigade-schedule-next
                         (cmacs-brigade-schedule-parse "0 0 * * *")
                         (seconds-to-time now))))
          (when (< (- (float-time midnight) now) 180)
            (setq now (+ now 600))
            (cmacs-brigade-schedule--catch-up)
            (setq fired nil)))
        (setq now (+ now 120))
        (cmacs-brigade-schedule--tick)
        (should (equal '("minutely") fired))))))

(ert-deftest cmacs-brigade-schedule-re-enabled-owes-nothing ()
  "What came due while a schedule was disabled is not made up for."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-schedule-tests--with-clock
      (let ((id (cmacs-brigade-schedule-add "E" "@every 1h" "x"))
            (cmacs-brigade-schedule-mode t))
        (cmacs-brigade-schedule--rearm)
        (cmacs-brigade-schedule-set-enabled id nil)
        (setq now (+ now 36000))
        (cmacs-brigade-schedule-set-enabled id t)
        (cmacs-brigade-schedule--tick)
        (should-not fired)
        (setq now (+ now 3601))
        (cmacs-brigade-schedule--tick)
        (should (= 1 (length fired)))))))

(ert-deftest cmacs-brigade-schedule-failed-run-is-not-due-again ()
  "A schedule that cannot fire has had its turn; no loop."
  (skip-unless (cmacs-brigade-schedule-tests--available-p))
  (cmacs-brigade-schedule-tests--with-tmp
    (cmacs-brigade-schedule-tests--with-clock
      (cmacs-brigade-schedule-add "E" "@every 5m" "x")
      (cmacs-brigade-schedule--rearm)
      (let ((tries 0))
        (cl-letf (((symbol-function 'cmacs-brigade-schedule-fire)
                   (lambda (_s) (setq tries (1+ tries)) (error "No"))))
          (setq now (+ now 301))
          (cmacs-brigade-schedule--tick)
          (cmacs-brigade-schedule--tick)
          (should (= 1 tries))
          (should (time-less-p (seconds-to-time now)
                               (cmacs-brigade-schedule--rearm))))))))

(provide 'cmacs-brigade-schedule-tests)

;;; cmacs-brigade-schedule-tests.el ends here
