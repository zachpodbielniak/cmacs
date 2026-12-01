;;; cmacs-clawtilla-office.el --- Who is where in the office  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; The office draws the fleet as people in a building.  This is the page
;; that says who is where in words, turns the office on, and chooses its
;; world; `cmacs-clawtilla-office-view' is the drawn one.
;;
;; Presence is never stored: it is what the daemon last saw, so the page
;; asks for the whole of it again on every event rather than patching it.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-clawtilla-page)

(declare-function cmacs-clawtilla-section--draw "cmacs-clawtilla-section")
(declare-function cmacs-clawtilla-section--load "cmacs-clawtilla-section")
(defvar cmacs-clawtilla-section--reply)
(defvar cmacs-clawtilla-section--rows)
(defvar cmacs-clawtilla-section--page)
(defvar cmacs-clawtilla-section--agent)

(declare-function cmacs-clawtilla-chat "cmacs-clawtilla-chat")
(declare-function cmacs-clawtilla-office-view "cmacs-clawtilla-office-view")

(defun cmacs-clawtilla-office--load (buffer conn)
  "Fetch the office on CONN into the section BUFFER."
  (let ((answers nil) (pending 3))
    (dolist (frame '((snapshot . "office.snapshot") (worlds . "office.worlds")
                     (custodians . "office.custodians")))
      (cmacs-clawtilla-request-both
       conn (cdr frame) nil
       (lambda (data text err)
         (push (list (car frame) data text err) answers)
         (setq pending (1- pending))
         (when (and (zerop pending) (buffer-live-p buffer))
           (with-current-buffer buffer
             (when (equal cmacs-clawtilla-section--page "office")
               (setq cmacs-clawtilla-section--reply answers)
               (setq cmacs-clawtilla-section--rows
                     (cmacs-clawtilla-get (cadr (assq 'snapshot answers))
                                          'participants))
               (cmacs-clawtilla-section--draw)))))))))

(defun cmacs-clawtilla-office--get (frame &rest path)
  "Return PATH within what FRAME answered."
  (apply #'cmacs-clawtilla-get
         (cadr (assq frame cmacs-clawtilla-section--reply)) path))

(defun cmacs-clawtilla-office--draw-controls ()
  "Draw whether the office is on, its world, and who keeps it."
  (let* ((on (eq t (cmacs-clawtilla-office--get 'snapshot 'enabled)))
         (team (cmacs-clawtilla-office--get 'custodians 'team))
         (generator (cmacs-clawtilla-office--get 'custodians 'generator))
         (world (cmacs-clawtilla-office--get 'worlds 'current)))
    (insert "  " (propertize (if on "The office is open" "The office is closed")
                             'face (if on 'cmacs-clawtilla-running
                                     'cmacs-clawtilla-stopped))
            "  " (cmacs-clawtilla-dim
                  (concat (if world (format "world: %s · " world) "")
                          "z draws it · ? opens, closes or changes it"))
            "\n")
    (when-let* ((why (cmacs-clawtilla-office--get 'snapshot 'why)))
      (insert "      " (cmacs-clawtilla-dim why) "\n"))
    (dolist (refused (cmacs-clawtilla-office--get 'worlds 'refused))
      (insert "      " (propertize (format "refused: %s"
                                           (if (stringp refused) refused
                                             (alist-get 'reason refused)))
                                   'face 'cmacs-clawtilla-error)
              "\n"))
    (insert "      "
            (cmacs-clawtilla-dim
             (if team
                 (format "%s keeps it; characters are made with %s" team
                         (if (member generator '(nil "")) "nothing yet"
                           generator))
               "Nobody keeps it.  ? then K makes a custodial team: a lead, an asset steward and a set designer."))
            "\n\n")))

(defun cmacs-clawtilla-office--draw ()
  "Draw the Office page."
  (if (null cmacs-clawtilla-section--reply)
      (insert "  " (cmacs-clawtilla-dim "asking the daemon…") "\n")
    (cmacs-clawtilla-office--draw-controls)
    (let ((raw (cmacs-clawtilla-faithful-get
                (cmacs-clawtilla-faithful
                 (nth 2 (assq 'snapshot cmacs-clawtilla-section--reply)))
                'participants)))
      (if (null cmacs-clawtilla-section--rows)
          (insert "  " (cmacs-clawtilla-dim "nobody is here") "\n")
        (seq-do-indexed
         (lambda (who index)
           (let ((view (cmacs-clawtilla-ask-parsed
                        "office-roster"
                        :participant
                        (cons :json (cmacs-clawtilla-faithful-text
                                     (cmacs-clawtilla-faithful-get raw index)))
                        :now (cmacs-clawtilla-office--get 'snapshot 'now))))
             (cmacs-clawtilla-insert-section
              :type 'office-person :value who :level 1 :foldable nil
              :heading
              (concat
               (propertize (format "%-18s" (or (alist-get 'name who)
                                               (alist-get 'id who) "?"))
                           'face 'cmacs-clawtilla-agent)
               ;; The line starts with what they are doing, so the badge
               ;; the GTK client puts beside it would say it twice.
               " " (propertize (or (alist-get 'line view)
                                   (alist-get 'activity view) "")
                               'face (cmacs-clawtilla-page-tone-face
                                      (alist-get 'tone view)))
               (pcase (alist-get 'kind who)
                 ("grok_bot" (cmacs-clawtilla-dim "  remote"))
                 ("ephemeral" (cmacs-clawtilla-dim "  helper"))
                 ((or 'nil "agent") "")
                 (kind (cmacs-clawtilla-dim (format "  %s" kind))))))))
         cmacs-clawtilla-section--rows)))))

(defun cmacs-clawtilla-office--need-page ()
  "Signal unless this is the Office page."
  (unless (equal cmacs-clawtilla-section--page "office")
    (user-error "Not the Office page")))

(defun cmacs-clawtilla-office--change (payload said)
  "Send `office.set' with PAYLOAD, say SAID, and reload."
  (let ((buffer (current-buffer)))
    (cmacs-clawtilla-request
     (cmacs-clawtilla-current) "office.set" payload
     (lambda (_data err)
       (message "clawtilla: %s" (or err said))
       (when (buffer-live-p buffer)
         (cmacs-clawtilla-section--load buffer))))))

(defun cmacs-clawtilla-office-toggle ()
  "Open the office, or close it."
  (interactive)
  (cmacs-clawtilla-office--need-page)
  (let ((on (eq t (cmacs-clawtilla-office--get 'snapshot 'enabled))))
    (cmacs-clawtilla-office--change
     ;; Text, as the GTK client sends it.
     (list (cons 'enabled (if on "false" "true")))
     (if on "the office is closed" "the office is open"))))

(defun cmacs-clawtilla-office-world (world)
  "Move the office into WORLD, a pack the daemon has."
  (interactive
   (progn
     (cmacs-clawtilla-office--need-page)
     (let* ((choices (mapcar (lambda (w)
                               (cons (format "%s%s" (or (alist-get 'name w)
                                                        (alist-get 'id w))
                                             (if (eq t (alist-get 'has_3d w))
                                                 "  2D and 3D" ""))
                                     (alist-get 'id w)))
                             (cmacs-clawtilla-office--get 'worlds 'worlds)))
            (pick (completing-read "World: " choices nil t)))
       (list (cdr (assoc pick choices))))))
  (cmacs-clawtilla-office--change (list (cons 'world world))
                               (format "the office is now %s" world)))

(defun cmacs-clawtilla-office-custodians ()
  "Make the custodial team that keeps the office."
  (interactive)
  (cmacs-clawtilla-office--need-page)
  (when (cmacs-clawtilla-office--get 'custodians 'team)
    (user-error "%s already keeps it"
                (cmacs-clawtilla-office--get 'custodians 'team)))
  (when (yes-or-no-p "Create a custodial team of agents? ")
    (let ((buffer (current-buffer)))
      (cmacs-clawtilla-request
       (cmacs-clawtilla-current) "office.custodians_install" nil
       (lambda (data err)
         (message "clawtilla: %s"
                  (or err (format "made %s" (alist-get 'team data))))
         (when (buffer-live-p buffer)
           (cmacs-clawtilla-section--load buffer)))))))

(defun cmacs-clawtilla-office-visit (who)
  "Open the conversation with WHO, a participant of the office."
  (if (member (alist-get 'kind who) '(nil "agent" "ephemeral"))
      (cmacs-clawtilla-chat
       (cmacs-clawtilla-current)
       (or (seq-find (lambda (agent)
                       (equal (alist-get 'id agent) (alist-get 'id who)))
                     (cmacs-clawtilla-connection-agents
                      (cmacs-clawtilla-current)))
           who))
    (user-error "%s is not one of this fleet's agents" (alist-get 'name who))))

(provide 'cmacs-clawtilla-office)

;;; cmacs-clawtilla-office.el ends here
