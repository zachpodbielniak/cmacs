;;; cmacs-clawtilla-point.el --- Ask about what is under the pointer  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; Point and Chat, clawtilla's: `M-x cmacs-clawtilla-point' takes what is
;; under the mouse pointer -- the window, a picture around the pointer, the
;; text there -- and opens a small buffer to ask an agent about it.
;; Reading the screen, choosing the agent and putting the message together
;; are libclawt's (clawt-point-capture.h, clawt-point-session.h).
;;
;; It has no key of its own; under gowl, bind the command to one, since the
;; pointer is usually over another program.
;;
;; What must not be captured is decided three times: by the deny list of
;; clawtilla's point.yaml, before anything is read; by this Emacs's
;; journal filters; and by `cmacs-gowl-edit-field-deny'.  When something
;; those filters exclude is on the screen no picture is taken at all.
;; What was captured is in memory only, and leaves it when you send.
;;
;; Drawing on the picture is the GTK client's.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-redact)

(declare-function cmacs-clawtilla--point-capture
                  "cmacs-clawtilla-point-defuns.c")
(declare-function cmacs-clawtilla--point-drop
                  "cmacs-clawtilla-point-defuns.c")
(declare-function cmacs-clawtilla--point-image
                  "cmacs-clawtilla-point-defuns.c")
(declare-function cmacs-clawtilla--point-open
                  "cmacs-clawtilla-point-defuns.c")
(declare-function cmacs-clawtilla--point-set-agent
                  "cmacs-clawtilla-point-defuns.c")
(declare-function cmacs-clawtilla--point-state
                  "cmacs-clawtilla-point-defuns.c")
(declare-function cmacs-clawtilla--point-send
                  "cmacs-clawtilla-point-defuns.c")
(declare-function cmacs-clawtilla--point-close
                  "cmacs-clawtilla-point-defuns.c")
(declare-function cmacs-clawtilla--point-set
                  "cmacs-clawtilla-point-defuns.c")
(declare-function cmacs-gowl-edit-field--denied-p "cmacs-gowl-edit-field")
(declare-function cmacs-clawtilla-chat "cmacs-clawtilla-chat")
(declare-function cmacs-clawtilla-read-agent "cmacs-clawtilla-page")

(defcustom cmacs-clawtilla-point-image-width 480
  "How wide, in pixels, the captured picture is drawn at most."
  :type 'integer
  :group 'cmacs-clawtilla)

(defvar-local cmacs-clawtilla-point--id nil
  "The conversation this buffer shows.")

(defvar-local cmacs-clawtilla-point--capture nil
  "What was captured for this buffer, as an alist.")

(defun cmacs-clawtilla-point--allowed (capture)
  "Return CAPTURE as an agent may be told of it, or nil if it may not.
Asked as code writing for a model, however this was reached."
  (let ((app (alist-get 'app capture))
        (title (alist-get 'title capture)))
    (and (not (and (require 'cmacs-gowl-edit-field nil t)
                   (cmacs-gowl-edit-field--denied-p (or app "")
                                                    (or title ""))))
         ;; The message is libclawt's, with the names in it: a rule that
         ;; only rewrites one is a rule this cannot keep, so it refuses.
         (equal (cons app title)
                (cmacs-redact-as-model (cmacs-redact-window app title)))
         capture)))

(defun cmacs-clawtilla-point--draw ()
  "Draw this buffer's picture and conversation."
  (let* ((inhibit-read-only t)
         (capture cmacs-clawtilla-point--capture)
         (json (cmacs-clawtilla--point-state cmacs-clawtilla-point--id))
         (state (and json (cmacs-clawtilla--parse json)))
         (image (and (eq t (alist-get 'image capture)) (display-images-p)
                     (cmacs-clawtilla--point-image (alist-get 'id capture)))))
    (erase-buffer)
    (insert (propertize (format "Ask %s" (or (alist-get 'name state)
                                             (alist-get 'agent state)
                                             "an agent"))
                        'face 'cmacs-clawtilla-heading)
            "\n" (or (alist-get 'title capture) (alist-get 'app capture) "")
            "\n")
    (when (alist-get 'detail capture)
      (insert (cmacs-clawtilla-dim (alist-get 'detail capture)) "\n"))
    (dolist (note (alist-get 'notes capture))
      (insert (cmacs-clawtilla-dim note) "\n"))
    (when image
      (ignore-errors
        (insert "\n")
        (insert-image (create-image image 'png t :max-width
                                    cmacs-clawtilla-point-image-width))
        (insert "\n")))
    (dolist (turn (alist-get 'turns state))
      (insert "\n" (propertize (if (eq t (alist-get 'mine turn)) "You"
                                 (or (alist-get 'name state) "Agent"))
                               'face 'cmacs-clawtilla-agent)
              "\n" (or (alist-get 'text turn) "") "\n"))
    (unless (member (alist-get 'status state) '(nil ""))
      (insert "\n" (propertize (alist-get 'status state)
                               'face (if (equal "failed"
                                                (alist-get 'state state))
                                         'cmacs-clawtilla-error
                                       'cmacs-clawtilla-busy))
              "\n"))
    (insert "\n" (cmacs-clawtilla-dim
                  "RET ask  w hand it over as work  a another agent  o open the conversation  q close")
            "\n")
    (goto-char (if (alist-get 'turns state) (point-max) (point-min)))))

(defun cmacs-clawtilla-point--say (work)
  "Read a message and send it, as a work item when WORK."
  (let ((id cmacs-clawtilla-point--id)
        (text (read-string (if work "What to do with it: " "Ask: "))))
    (when (string-blank-p text) (user-error "Nothing to send"))
    (unless (cmacs-clawtilla--point-send
             id work text
             (lambda (_json err) (when err (message "clawtilla: %s" err))))
      (user-error "This conversation has ended"))))

(defun cmacs-clawtilla-point-ask ()
  "Ask the agent something about what was captured, or go on asking."
  (interactive)
  (cmacs-clawtilla-point--say nil))

(defun cmacs-clawtilla-point-work ()
  "Hand what was captured to the agent as a piece of work."
  (interactive)
  (cmacs-clawtilla-point--say t))

(defun cmacs-clawtilla-point-agent (agent)
  "Ask AGENT rather than the one libclawt picked."
  (interactive (progn (require 'cmacs-clawtilla-page)
                      (list (cmacs-clawtilla-read-agent
                             "Ask: " cmacs-clawtilla-connection))))
  (cmacs-clawtilla--point-set-agent cmacs-clawtilla-point--id agent)
  (cmacs-clawtilla-point--draw))

(defun cmacs-clawtilla-point-chat ()
  "Open the whole conversation with the agent asked."
  (interactive)
  (let ((agent (alist-get 'agent
                          (cmacs-clawtilla--parse
                           (or (cmacs-clawtilla--point-state
                                cmacs-clawtilla-point--id)
                               "null")))))
    (unless agent (user-error "Nobody is being asked yet"))
    (cmacs-clawtilla-chat cmacs-clawtilla-connection
                          (list (cons 'id agent)))))

(defun cmacs-clawtilla-point--forget ()
  "Let go of what this buffer holds, the picture included."
  (when cmacs-clawtilla-point--id
    (cmacs-clawtilla--point-close cmacs-clawtilla-point--id))
  (when cmacs-clawtilla-point--capture
    (cmacs-clawtilla--point-drop
     (alist-get 'id cmacs-clawtilla-point--capture))))

(defvar cmacs-clawtilla-point-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'cmacs-clawtilla-point-ask)
    (define-key map (kbd "w") #'cmacs-clawtilla-point-work)
    (define-key map (kbd "a") #'cmacs-clawtilla-point-agent)
    (define-key map (kbd "o") #'cmacs-clawtilla-point-chat)
    (define-key map (kbd "q") #'kill-buffer-and-window)
    map)
  "Keymap for `cmacs-clawtilla-point-mode'.")

(define-derived-mode cmacs-clawtilla-point-mode special-mode
  "Clawtilla-Point"
  "Major mode for asking an agent about what was under the pointer."
  :group 'cmacs-clawtilla
  (visual-line-mode 1)
  (add-hook 'kill-buffer-hook #'cmacs-clawtilla-point--forget nil t))

(cmacs-clawtilla-setup-evil cmacs-clawtilla-point-mode-map
                            'cmacs-clawtilla-point-mode)

(defun cmacs-clawtilla-point--open (conn capture agent)
  "Open a buffer on CONN about CAPTURE, asking AGENT if it is non-nil."
  (cmacs-clawtilla-request-raw
   conn "agent.list" nil
   (lambda (json err)
     (let* ((payload (and json (cmacs-clawtilla-payload-text json)))
            (agents (and payload (cmacs-clawtilla-member-json payload 'agents)))
            (chief (and payload
                        (cmacs-clawtilla-get (cmacs-clawtilla--parse payload)
                                             'chief_of_staff)))
            (handle (cmacs-clawtilla-connection-handle conn))
            (id (and agents handle
                     (cmacs-clawtilla--point-open
                      handle (alist-get 'id capture) agents
                      (and (stringp chief) chief) agent))))
       (if (null id)
           (progn (cmacs-clawtilla--point-drop (alist-get 'id capture))
                  (message "clawtilla: %s" (or err "there is nobody to ask")))
         (let ((buffer (generate-new-buffer "*clawtilla point*")))
           (with-current-buffer buffer
             (cmacs-clawtilla-point-mode)
             (setq-local cmacs-clawtilla-connection conn)
             (setq cmacs-clawtilla-point--id id)
             (setq cmacs-clawtilla-point--capture capture)
             (cmacs-clawtilla-point--draw))
           (cmacs-clawtilla-display buffer)))))))

;;;###autoload
(defun cmacs-clawtilla-point (&optional agent)
  "Ask an agent about what is under the mouse pointer.

What is there is captured first, before anything on the screen moves, and
shown to you; nothing is sent until you ask.  libclawt picks the agent, or
AGENT is asked; with a prefix argument, read which."
  (interactive
   (list (and current-prefix-arg
              (progn (require 'cmacs-clawtilla-page)
                     (cmacs-clawtilla-read-agent "Ask: ")))))
  (let ((conn (cmacs-clawtilla-current)))
    (cmacs-clawtilla--point-capture
     (cmacs-redact-as-model (cmacs-redact-capture-refused-p 'desktop))
     (lambda (json err)
       (let ((capture (and json (cmacs-clawtilla--parse json))))
         (cond
          ((null capture) (message "clawtilla: %s" err))
          ((cmacs-clawtilla-point--allowed capture)
           (cmacs-clawtilla-point--open conn capture agent))
          (t
           (cmacs-clawtilla--point-drop (alist-get 'id capture))
           (message "clawtilla: that window is not to be captured"))))))))

(defun cmacs-clawtilla-point-set (key value)
  "Set KEY of clawtilla's Point and Chat settings to VALUE.

They are point.yaml's, shared with every clawtilla client here: the deny
list, how large the picture is, how long remote view lasts, and what it
offers.  The keys and what they mean are libclawt's."
  (interactive
   (let* ((answer (cmacs-clawtilla-ask-parsed "point-settings"))
          (settings (alist-get 'settings answer))
          (completion-extra-properties
           (list :annotation-function
                 (lambda (key)
                   (let ((entry (seq-find (lambda (s)
                                            (equal key (alist-get 'key s)))
                                          settings)))
                     (format "  %s: %s" (alist-get 'title entry)
                             (alist-get 'value entry)))))))
     (when (alist-get 'error answer)
       (user-error "%s" (alist-get 'error answer)))
     (dolist (problem (alist-get 'problems answer))
       (message "clawtilla: %s" problem))
     (let* ((key (completing-read
                  "Setting: "
                  (mapcar (lambda (s) (alist-get 'key s)) settings) nil t))
            (entry (seq-find (lambda (s) (equal key (alist-get 'key s)))
                             settings))
            (prompt (format "%s\n%s: " (alist-get 'doc entry) key))
            (choices (alist-get 'choices entry)))
       (list key (if choices
                     (completing-read prompt choices nil t nil nil
                                      (alist-get 'value entry))
                   (read-string prompt (alist-get 'value entry)))))))
  (cmacs-clawtilla--point-set
   key value
   (lambda (_json err)
     (message "clawtilla: %s" (or err (format "%s saved" key))))))

(defun cmacs-clawtilla-point--on-event (conn kind data)
  "Draw again the buffer on CONN that DATA names, when KIND is a change."
  (when (equal kind "client.point")
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and (derived-mode-p 'cmacs-clawtilla-point-mode)
                   (eq cmacs-clawtilla-connection conn)
                   (eql (alist-get 'id data) cmacs-clawtilla-point--id))
          (cmacs-clawtilla-point--draw))))))

(when (fboundp 'cmacs-clawtilla--point-capture)
  (add-hook 'cmacs-clawtilla-event-hook #'cmacs-clawtilla-point--on-event))

(provide 'cmacs-clawtilla-point)

;;; cmacs-clawtilla-point.el ends here
