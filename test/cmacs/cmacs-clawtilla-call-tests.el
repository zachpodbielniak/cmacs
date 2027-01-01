;;; cmacs-clawtilla-call-tests.el --- Calls with a clawtilla agent  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; What can be held to without a daemon: that only a person opens the
;; microphone, what is said above a conversation, and how the events move
;; it.  The lines are libclawt's, asked with what a daemon sends.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-clawtilla nil t)
(require 'cmacs-clawtilla-call nil t)
(require 'cmacs-clawtilla-chat nil t)

(declare-function cmacs-clawtilla--call-open "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--call-state "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--call-mute "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--call-hang-up
                  "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--call-show "cmacs-clawtilla-call-defuns.c")
(declare-function cmacs-clawtilla--history "cmacs-clawtilla-call-defuns.c")
(defvar cmacs-clawtilla-call--others)
(defvar cmacs-clawtilla-call--said)
(defvar cmacs-clawtilla-call--saying)
(defvar cmacs-clawtilla-call--activity)
(defvar cmacs-clawtilla-call--trouble)
(defvar cmacs-clawtilla-call-gowl-toast)
(defvar cmacs-clawtilla-call-indicator)

(defmacro cmacs-clawtilla-call-tests--with (state &rest body)
  "Run BODY with the call this Emacs holds as STATE, an alist or nil."
  (declare (indent 1) (debug t))
  `(progn
     (skip-unless (fboundp 'cmacs-clawtilla--call-open))
     (let ((cmacs-clawtilla-call--others nil)
           (cmacs-clawtilla-call--said nil)
           (cmacs-clawtilla-call--saying nil)
           (cmacs-clawtilla-call--activity nil)
           (cmacs-clawtilla-call--trouble nil)
           (cmacs-clawtilla-call-gowl-toast nil)
           (global-mode-string global-mode-string)
           (held ,state))
       (cl-letf (((symbol-function 'cmacs-clawtilla-call-state)
                  (lambda () held))
                 ((symbol-function 'cmacs-clawtilla--connection-by-handle)
                  (lambda (handle) (and (eql handle 7) 'conn))))
         ,@body))))

(ert-deftest cmacs-clawtilla-call-only-a-person-calls ()
  "Nothing but a command opens the microphone, the camera or the screen.
Closing them is refused to nobody, and with no call there is nothing."
  (skip-unless (fboundp 'cmacs-clawtilla--call-open))
  (let ((results nil))
    (run-at-time
     0 nil
     (lambda ()
       (dolist (ask (list (lambda () (cmacs-clawtilla--call-open
                                      1 "chief" nil nil nil t #'ignore))
                          (lambda () (cmacs-clawtilla--call-show
                                      nil nil #'ignore))
                          (lambda () (cmacs-clawtilla--call-show
                                      t nil #'ignore))
                          (lambda () (cmacs-clawtilla--call-mute nil))))
         (push (condition-case err (progn (funcall ask) 'allowed)
                 (error (error-message-string err)))
               results))
       (push (cmacs-clawtilla--call-mute t) results)
       (push (cmacs-clawtilla--call-hang-up) results)))
    (with-timeout (5 (error "The timer did not run"))
      (while (< (length results) 6) (sleep-for 0.01)))
    (should-not (nth 0 results))
    (should-not (nth 1 results))
    (dolist (refused (nthcdr 2 results))
      (should (string-prefix-p "Only the user may" refused)))))

(ert-deftest cmacs-clawtilla-call-needs-a-connection ()
  "With no daemon there is no call, and none is left behind half made."
  (skip-unless (fboundp 'cmacs-clawtilla--call-open))
  (should (string-match-p
           "no connection"
           (error-message-string
            (should-error (cmacs-clawtilla--call-open
                           999999 "chief" nil nil nil t #'ignore)))))
  (should-not (cmacs-clawtilla--call-state))
  (should-error (cmacs-clawtilla--call-show nil nil #'ignore))
  (should-not (cmacs-clawtilla--history 999999 "chief" "user" #'ignore)))

(ert-deftest cmacs-clawtilla-call-banner-in-the-librarys-words ()
  "A call elsewhere and a ring are said above their own agent only."
  (cmacs-clawtilla-call-tests--with nil
    (setq cmacs-clawtilla-call--others
          '((conn :calls ((((call . "c1") (agent . "chief"))
                           . "{\"call\":\"c1\",\"agent\":\"chief\",\
\"state\":\"live\",\"started_at\":1700000000000000}"))
                  :rings ((((ring . "r1") (agent . "ada"))
                           . "{\"ring\":\"r1\",\"agent\":\"ada\",\
\"state\":\"ringing\",\"reason\":\"100% broken\"}")))))
    (should (string-match-p "On a call with chief"
                            (cmacs-clawtilla-call-banner 'conn "chief")))
    ;; % means something in a header line, and an agent wrote this.
    (should (string-match-p "ada is calling you: 100%% broken"
                            (cmacs-clawtilla-call-banner 'conn "ada")))
    (should-not (cmacs-clawtilla-call-banner 'conn "bob"))
    (should-not (cmacs-clawtilla-call-banner 'other "chief"))))

(ert-deftest cmacs-clawtilla-call-own-call-is-said-once ()
  "This Emacs's own call is its own line, with the microphone's state."
  (cmacs-clawtilla-call-tests--with
      (list (cons 'handle 7) (cons 'agent "chief") (cons 'call "c1")
            (cons 'connected t) (cons 'muted nil))
    (setq cmacs-clawtilla-call--others
          '((conn :calls ((((call . "c1") (agent . "chief")) . "{}")))))
    (should (string-match-p "On a call with chief: listening"
                            (cmacs-clawtilla-call-banner 'conn "chief")))
    (cmacs-clawtilla-call--redraw)
    (should (memq 'cmacs-clawtilla-call-indicator global-mode-string))
    (should (string-match-p "MIC" cmacs-clawtilla-call-indicator))
    (setf (alist-get 'muted held) t)
    (cmacs-clawtilla-call--redraw)
    (should (string-match-p "muted" cmacs-clawtilla-call-indicator))
    (setq held nil)
    (cmacs-clawtilla-call--redraw)
    (should-not cmacs-clawtilla-call-indicator)
    (should-not (memq 'cmacs-clawtilla-call-indicator
                      (ensure-list global-mode-string)))))

(ert-deftest cmacs-clawtilla-call-follows-its-events ()
  "Captions, activity and trouble are this call's; another's asks again."
  (cmacs-clawtilla-call-tests--with
      (list (cons 'handle 7) (cons 'agent "chief") (cons 'call "c1")
            (cons 'connected t))
    (let* ((asked 0)
           (event (lambda (kind &rest detail)
                    (cmacs-clawtilla-call--on-event
                     'conn kind (list (cons 'subject "chief")
                                      (cons 'detail detail))))))
      (cl-letf (((symbol-function 'cmacs-clawtilla-call--refresh)
                 (lambda (_conn) (cl-incf asked))))
        (funcall event "call.transcript" '(call . "c1") '(who . "caller")
                 '(text . "how is") '(final . "false"))
        (should (equal '("caller" . "how is") cmacs-clawtilla-call--saying))
        (funcall event "call.transcript" '(call . "c1") '(who . "caller")
                 '(text . "how is the build") '(final . "true"))
        (should-not cmacs-clawtilla-call--saying)
        (funcall event "call.transcript" '(call . "c2") '(who . "caller")
                 '(text . "somebody else") '(final . "true"))
        (should (equal '(("caller" . "how is the build"))
                       cmacs-clawtilla-call--said))
        (funcall event "call.changed" '(call . "c1") '(activity . "speaking")
                 '(trouble . ""))
        (should (equal "speaking" cmacs-clawtilla-call--activity))
        (should-not cmacs-clawtilla-call--trouble)
        (should (= asked 0))
        (funcall event "call.changed" '(call . "c2") '(activity . "speaking"))
        (funcall event "call.ring" '(ring . "r1") '(agent . "ada")
                 '(state . "ringing") '(reason . "done"))
        (should (= asked 2))))))

(ert-deftest cmacs-clawtilla-call-export-is-the-whole-of-it ()
  "An export keeps what a body holds from being a heading of its own."
  (skip-unless (fboundp 'cmacs-clawtilla-chat--export-to))
  (let ((file (make-temp-file "clawt-export" nil ".org")))
    (unwind-protect
        (progn
          (cmacs-clawtilla-chat--export-to
           file "chief"
           '((caveat . "Only the end.")
             (messages ((sender . "user") (ts . 1700000000)
                        (body . "* not a heading\nplain"))
                       ((sender . "chief") (ts . 0) (body . "ok")))))
          (with-temp-buffer
            (insert-file-contents file)
            (should (= 2 (how-many "^\\* " (point-min) (point-max))))
            (should (search-forward "Only the end." nil t))
            (should (search-forward "\n,* not a heading\n" nil t))))
      (delete-file file))))

(provide 'cmacs-clawtilla-call-tests)
;;; cmacs-clawtilla-call-tests.el ends here
