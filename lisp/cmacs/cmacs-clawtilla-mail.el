;;; cmacs-clawtilla-mail.el --- Agents' own email, and the fleet's mail server  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; An agent can have an address of its own, on AgentMail or on the Stalwart
;; server clawtilla runs.  This page says which agents do, whether each
;; inbox is live, and how the server is.
;;
;; Nothing here reads mail.  The daemon lists addresses and state; bodies
;; stay between the agent and its inbox.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-clawtilla-page)

(defun cmacs-clawtilla-mail--server-state ()
  "Return what libclawt says about the mail server's state."
  (cmacs-clawtilla-ask-parsed
   "broker-state"
   :state (cmacs-clawtilla-page-data 'server 'state)
   :enabled (if (equal (cmacs-clawtilla-page-data 'server 'mode) "managed")
                t :false)))

(defun cmacs-clawtilla-mail--draw-server ()
  "Draw the mail server."
  (let ((server (cmacs-clawtilla-page-data 'server))
        (state (cmacs-clawtilla-mail--server-state)))
    (insert "  " (propertize "Mail server" 'face 'cmacs-clawtilla-team)
            " — "
            (propertize (if (equal (alist-get 'mode server) "managed")
                            (or (alist-get 'label state)
                                (alist-get 'state server) "")
                          (or (alist-get 'state server) "off"))
                        'face (if (eq t (alist-get 'running state))
                                  'cmacs-clawtilla-running
                                'cmacs-clawtilla-stopped))
            "\n")
    (dolist (part '((detail . "%s") (note . "%s") (domain . "domain: %s")
                    (url . "reached at %s") (relay . "sends through %s")))
      (let ((value (alist-get (car part) server)))
        (when (and (stringp value) (not (string-empty-p value)))
          (insert "      " (cmacs-clawtilla-dim (format (cdr part) value))
                  "\n"))))
    (insert "\n")))

(defun cmacs-clawtilla-mail--wake (inbox)
  "Return when mail to INBOX wakes its agent."
  (let ((wake (alist-get 'wake inbox))
        (delay (or (alist-get 'wake_delay_minutes inbox) 0)))
    (concat (or wake "")
            (if (> delay 0) (format ", after %d min" delay) ""))))

(defun cmacs-clawtilla-mail--draw ()
  "Draw the Mail page."
  (cmacs-clawtilla-mail--draw-server)
  (insert "  " (propertize "Inboxes" 'face 'cmacs-clawtilla-team) "\n")
  (let ((inboxes (cmacs-clawtilla-page-data 'inboxes 'inboxes)))
    (if (null inboxes)
        (cmacs-clawtilla-page-insert-note
         "No agent has an address"
         "`clawtilla inbox provision' gives one an address on AgentMail or on this fleet's server.")
      (dolist (inbox inboxes)
        (cmacs-clawtilla-page-insert-row
         'inbox inbox
         (concat (propertize (format "%-14s" (or (alist-get 'agent inbox) "?"))
                             'face 'cmacs-clawtilla-agent)
                 " " (or (alist-get 'address inbox) "")
                 "  " (propertize
                       (cond ((eq t (alist-get 'streaming inbox)) "live")
                             ((eq t (alist-get 'live inbox)) "polled")
                             (t "not live"))
                       'face (if (eq t (alist-get 'live inbox))
                                 'cmacs-clawtilla-running
                               'cmacs-clawtilla-stopped)))
         (concat (or (alist-get 'service inbox) "") " · "
                 (or (alist-get 'label inbox) "") " · wakes: "
                 (cmacs-clawtilla-mail--wake inbox))
         (alist-get 'error inbox))))))

(defun cmacs-clawtilla-mail-check ()
  "Poll the inbox at point now."
  (interactive)
  (let ((inbox (cmacs-clawtilla-page-row 'inbox)))
    (cmacs-clawtilla-page-send
     "inbox.check" (list (cons 'agent (alist-get 'agent inbox))
                         (cons 'label (alist-get 'label inbox)))
     (format "asked %s's inbox" (alist-get 'agent inbox)))))

(defun cmacs-clawtilla-mail--server-act (kind allowed verb)
  "Send KIND if the server's state allows ALLOWED; VERB names it."
  (unless (equal (cmacs-clawtilla-page-data 'server 'mode) "managed")
    (user-error "Only a mail server clawtilla runs can %s from here" verb))
  (unless (eq t (alist-get allowed (cmacs-clawtilla-mail--server-state)))
    (user-error "The mail server cannot %s from the state it is in" verb))
  (cmacs-clawtilla-page-send kind nil (format "asked it to %s" verb)))

(defun cmacs-clawtilla-mail-server-start ()
  "Start the fleet's mail server."
  (interactive)
  (cmacs-clawtilla-mail--server-act "mailserver.start" 'start "start"))

(defun cmacs-clawtilla-mail-server-stop ()
  "Stop the fleet's mail server."
  (interactive)
  (cmacs-clawtilla-mail--server-act "mailserver.stop" 'stop "stop"))

(defun cmacs-clawtilla-mail-server-restart ()
  "Restart the fleet's mail server."
  (interactive)
  (cmacs-clawtilla-mail--server-act "mailserver.restart" 'restart "restart"))

(cmacs-clawtilla-define-page "mail"
  :title "Mail"
  :intro "Agents' own addresses, and the mail server this fleet runs for them."
  :fetch '((server "mailserver.status") (inboxes "inbox.list"))
  :draw #'cmacs-clawtilla-mail--draw
  :events "\\`\\(inbox\\|mailserver\\)\\."
  :verbs '(("c" "check it now" cmacs-clawtilla-mail-check)
           ("s" "start the server" cmacs-clawtilla-mail-server-start)
           ("S" "stop it" cmacs-clawtilla-mail-server-stop)
           ("R" "restart it" cmacs-clawtilla-mail-server-restart)))

;;;###autoload
(defun cmacs-clawtilla-mail (&optional conn)
  "Show agents' addresses and the mail server, on CONN."
  (interactive)
  (cmacs-clawtilla-page-open "mail" conn))

(provide 'cmacs-clawtilla-mail)

;;; cmacs-clawtilla-mail.el ends here
