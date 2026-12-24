;;; cmacs-clawtilla-view.el --- Showing your screen to an agent  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; Remote view, clawtilla's: for a while, the agent of one conversation
;; may look at this machine's screen, or act on it as well.  libclawt does
;; the work (clawt-view-host.h) -- which tools there are, serving them,
;; ending the lease -- and this file turns it on and off, and says that it
;; is on above the conversation for as long as it is.
;;
;; Only a command you ran can turn it on; the C primitive refuses a hook,
;; a timer, an agent and an RPC.  Turning it off is refused to nobody.
;;
;; What the agent may not see is the deny list of clawtilla's point.yaml
;; (`cmacs-clawtilla-point-set').  The journal's filters are this Emacs's:
;; they cover what cmacs itself says, which is the line sent along with a
;; message, and a call that reaches cmacs's own MCP server.  They do not
;; cover a picture the agent takes of the screen.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-redact)

(declare-function cmacs-clawtilla--view-follow
                  "cmacs-clawtilla-remote-defuns.c")
(declare-function cmacs-clawtilla--view-lease
                  "cmacs-clawtilla-remote-defuns.c")
(declare-function cmacs-clawtilla--view-offer
                  "cmacs-clawtilla-remote-defuns.c")
(declare-function cmacs-clawtilla--view-withdraw
                  "cmacs-clawtilla-remote-defuns.c")
(declare-function cmacs-clawtilla--view-withdraw-all
                  "cmacs-clawtilla-remote-defuns.c")
(declare-function cmacs-clawtilla--view-context
                  "cmacs-clawtilla-remote-defuns.c")
(declare-function cmacs-clawtilla-chat--banner "cmacs-clawtilla-chat")
(defvar cmacs-clawtilla-chat--room)
(defvar cmacs-clawtilla-chat--agent)

(defun cmacs-clawtilla-view-lease (conn room agent)
  "Return how remote view stands on CONN in ROOM, or in AGENT's, or nil.
An alist: `label', `color', `drive' and `mine'."
  (when-let* ((handle (and (cmacs-clawtilla-connection-p conn)
                           (cmacs-clawtilla-connection-handle conn)))
              (json (cmacs-clawtilla--view-lease handle room agent)))
    (cmacs-clawtilla--parse json)))

(defun cmacs-clawtilla-view-banner (conn room agent)
  "Return the line said above the conversation in ROOM with AGENT, or nil.
CONN is its connection.  The words and the colour are libclawt's."
  (when-let* ((lease (cmacs-clawtilla-view-lease conn room agent)))
    (concat (propertize (format " %s " (alist-get 'label lease))
                        'face (list :background (alist-get 'color lease)
                                    :foreground "white" :weight 'bold))
            " ")))

(defun cmacs-clawtilla-view--line (json)
  "Return the context line in JSON that may be sent, or nil."
  (when-let* ((line (alist-get 'line (and json (cmacs-clawtilla--parse json)))))
    (cmacs-redact-as-model
      (and (stringp line)
           (not (cmacs-redact-capture-refused-p 'window))
           (cmacs-redact-text line)))))

(defun cmacs-clawtilla-view-decorate (conn room agent body callback)
  "Call CALLBACK with BODY, headed by what is on this screen when it is shown.

ROOM or AGENT names the conversation on CONN.  Called at once unless this
Emacs is the one being shown there; then within half a second."
  (unless (and (eq t (alist-get 'mine
                                (cmacs-clawtilla-view-lease conn room agent)))
               (cmacs-clawtilla--view-context
                (cmacs-clawtilla-connection-handle conn) room agent
                (lambda (json _err)
                  (let ((line (ignore-errors
                                (cmacs-clawtilla-view--line json))))
                    (funcall callback
                             (if line (concat line "\n\n" body) body))))))
    (funcall callback body)))

(defun cmacs-clawtilla-view-toggle ()
  "Show this screen to the agent of this conversation, or stop.

Asks whether the agent may only look or may also use the mouse and the
keyboard.  It ends by itself after the time clawtilla's settings give."
  (interactive)
  (let* ((conn (cmacs-clawtilla-current))
         (handle (cmacs-clawtilla-connection-handle conn))
         (room cmacs-clawtilla-chat--room)
         (agent cmacs-clawtilla-chat--agent)
         (who (or agent room "this conversation")))
    (if (cmacs-clawtilla-view-lease conn room agent)
        (progn (cmacs-clawtilla--view-withdraw handle room agent)
               (message "clawtilla: %s no longer sees your screen" who))
      (let ((mode (completing-read
                   (format "Let %s: " who)
                   '("look at the screen" "look and control it") nil t)))
        (unless (and (equal mode "look and control it")
                     (not (yes-or-no-p
                           (format "Let %s use your mouse and keyboard? "
                                   who))))
          (unless (cmacs-clawtilla--view-offer
                   handle room agent (equal mode "look and control it")
                   (lambda (json err)
                     (message "clawtilla: %s"
                              (or err
                                  (alist-get 'label
                                             (cmacs-clawtilla--parse json))))))
            (user-error "%s" (cmacs-clawtilla-link-notice conn))))))))

;;;###autoload
(defun cmacs-clawtilla-view-off-everywhere ()
  "Stop showing this screen, or any, to every agent of every daemon."
  (interactive)
  (dolist (conn cmacs-clawtilla-connections)
    (cmacs-clawtilla--view-withdraw-all
     (cmacs-clawtilla-connection-handle conn)))
  (message "clawtilla: no agent sees a screen"))

(defun cmacs-clawtilla-view--on-event (conn kind _data)
  "Say above every conversation on CONN how it stands, when KIND is a change."
  (when (equal kind "client.view")
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and (derived-mode-p 'cmacs-clawtilla-chat-mode)
                   (eq cmacs-clawtilla-connection conn))
          (cmacs-clawtilla-chat--banner conn)
          (force-mode-line-update))))))

(defun cmacs-clawtilla-view--on-state (conn state)
  "Follow the leases of CONN once its STATE is connected.
One made by another client is said here as well."
  (when (eq state 'connected)
    (cmacs-clawtilla--view-follow (cmacs-clawtilla-connection-handle conn))))

(when (fboundp 'cmacs-clawtilla--view-follow)
  (add-hook 'cmacs-clawtilla-event-hook #'cmacs-clawtilla-view--on-event)
  (add-hook 'cmacs-clawtilla-state-hook #'cmacs-clawtilla-view--on-state))

(provide 'cmacs-clawtilla-view)

;;; cmacs-clawtilla-view.el ends here
