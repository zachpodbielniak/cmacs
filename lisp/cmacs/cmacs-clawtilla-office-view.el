;;; cmacs-clawtilla-office-view.el --- The drawn office, in a buffer  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; The office in 2D or 3D, drawn in this process by clawtilla's own scene
;; on libregnum -- the same code as `clawtilla-office' and the lrg client,
;; so the people, their faces, their walking and the usage board are
;; theirs.  It works under pgtk and under `emacs --lrg'.
;;
;; The camera's keys (WASD, the arrows, Q and E, F) go to the scene while
;; its window is selected, and no others: everything else is Emacs's.  A
;; click on somebody opens their conversation.
;;
;; Nothing is drawn while the buffer is in no window, and the clock stops
;; a little after the last person has sat down: a still office costs
;; nothing.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'transient)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)

(declare-function cmacs-libregnum-mode "cmacs-libregnum")
(declare-function cmacs-libregnum-set-animated "cmacs-libregnum-defuns.c")
(declare-function cmacs-clawtilla-chat "cmacs-clawtilla-chat")
(declare-function cmacs-clawtilla-office--attach
                  "cmacs-clawtilla-office-defuns.c")
(declare-function cmacs-clawtilla-office-attached-p
                  "cmacs-clawtilla-office-defuns.c")
(declare-function cmacs-clawtilla-office--key "cmacs-clawtilla-office-defuns.c")
(declare-function cmacs-clawtilla-office--dismiss
                  "cmacs-clawtilla-office-defuns.c")
(declare-function cmacs-clawtilla-office--set "cmacs-clawtilla-office-defuns.c")
(declare-function cmacs-clawtilla-office--state "cmacs-clawtilla-office-defuns.c")
(declare-function cmacs-clawtilla-office--set-adapter-directory
                  "cmacs-clawtilla-office-defuns.c")

(defcustom cmacs-clawtilla-office-mode "2d"
  "How the office is drawn when it is opened."
  :type '(choice (const "2d") (const "3d"))
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-office-zoom "fit"
  "How large the 2D office is drawn: one of libclawt's zooms."
  :type '(choice (const "fit") (const "pixel") (const "1x") (const "2x") string)
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-office-usage "world"
  "Where what is left of the plans is drawn in the office."
  :type '(choice (const :tag "On the wall" "world")
                 (const :tag "In the corner" "corner")
                 (const :tag "Nowhere" "off") string)
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-office-fps 30
  "Frames a second while anything in the office moves."
  :type 'natnum
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-office-idle-seconds 4
  "How long nothing must move before the office stops being redrawn."
  :type 'number
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-office-adapter-directory nil
  "Where world adapters may be loaded from; nil for nowhere.
An adapter is native code a world asks for by name, the world comes from
the daemon, and it runs inside Emacs.  Set this only to a directory
whose every library you trust.  A world that needs one and may not have
it says so; the others are drawn as usual."
  :type '(choice (const :tag "Nowhere" nil) directory)
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-office-slow-ms 120
  "A 3D frame costing more than this many milliseconds is too slow.
After a few of them the office goes back to 2D and says so.  It draws on
the thread Emacs runs on -- the desktop's, under `--gowl' -- and a 3D
world on a software renderer can cost most of a second a frame.  nil
never goes back."
  :type '(choice (const :tag "Never go back" nil) natnum)
  :group 'cmacs-clawtilla)

(defconst cmacs-clawtilla-office-view--keys
  '(("w" . 87) ("a" . 65) ("s" . 83) ("d" . 68) ("q" . 81) ("e" . 69)
    ("f" . 70)
    ("<right>" . 262) ("<left>" . 263) ("<down>" . 264) ("<up>" . 265))
  "The camera's keys and the raylib code each is.
Which of them does what is the scene's binding table; a code it has no
use for is simply not used.")

(defvar-local cmacs-clawtilla-office-view--timer nil)
(defvar-local cmacs-clawtilla-office-view--moved 0.0
  "When anything in this office last moved.")

(defvar-local cmacs-clawtilla-office-view--people nil
  "How many people the mode line was last drawn with.")
(defvar-local cmacs-clawtilla-office-view--slow 0
  "How many looks in a row found this office's 3D too slow.")

(defun cmacs-clawtilla-office-view--watch-cost (state)
  "Go back to 2D when STATE has said for a while that 3D costs too much."
  (if (and cmacs-clawtilla-office-slow-ms
           (equal (plist-get state :mode) "3d")
           (> (plist-get state :frame-ms) cmacs-clawtilla-office-slow-ms))
      (setq cmacs-clawtilla-office-view--slow
            (1+ cmacs-clawtilla-office-view--slow))
    (setq cmacs-clawtilla-office-view--slow 0))
  (when (> cmacs-clawtilla-office-view--slow 4)
    (setq cmacs-clawtilla-office-view--slow 0)
    (cmacs-clawtilla-office-view--set 'mode "2d")
    (message "The office is back in 2D: a 3D frame costs %d ms here (`cmacs-clawtilla-office-slow-ms')"
             (plist-get state :frame-ms))))

(defun cmacs-clawtilla-office-view--set (what value)
  "Set WHAT of this office to VALUE."
  (cmacs-clawtilla-office--set (current-buffer) what value)
  (setq cmacs-clawtilla-office-view--moved (float-time))
  (force-mode-line-update))

(defun cmacs-clawtilla-office-view-key ()
  "Move the camera with the key this command is bound to."
  (interactive)
  (let* ((base (event-basic-type last-command-event))
         (name (if (characterp base) (char-to-string base)
                 (format "<%s>" base)))
         (code (cdr (assoc name cmacs-clawtilla-office-view--keys))))
    (when code
      (setq cmacs-clawtilla-office-view--moved (float-time))
      (cmacs-clawtilla-office--key
       (current-buffer) code
       (and (memq 'shift (event-modifiers last-command-event)) t)))))

(defun cmacs-clawtilla-office-view-toggle-mode ()
  "Draw the office in 3D, or back in 2D."
  (interactive)
  (let* ((state (cmacs-clawtilla-office--state (current-buffer)))
         (mode (if (equal (plist-get state :mode) "2d") "3d" "2d")))
    (when (and (equal mode "3d") (not (plist-get state :has-3d)))
      (user-error "This world has no 3D level"))
    (setq cmacs-clawtilla-office-mode mode)
    (cmacs-clawtilla-office-view--set 'mode mode)))

(defun cmacs-clawtilla-office-view-zoom (zoom)
  "Draw the 2D office at ZOOM."
  (interactive (list (completing-read "Zoom: " '("fit" "pixel" "1x" "2x")
                                      nil t)))
  (setq cmacs-clawtilla-office-zoom zoom)
  (cmacs-clawtilla-office-view--set 'zoom zoom))

(defun cmacs-clawtilla-office-view-usage (where)
  "Draw what is left of the plans WHERE: on the wall, in the corner, or not."
  (interactive (list (completing-read "Plan allowances: "
                                      '("world" "corner" "off") nil t)))
  (setq cmacs-clawtilla-office-usage where)
  (cmacs-clawtilla-office-view--set 'usage where))

(defun cmacs-clawtilla-office-view-find (agent)
  "Turn the camera to AGENT, or stop following anybody with none."
  (interactive
   (list (let ((ids (mapcar (lambda (a) (alist-get 'id a))
                            (cmacs-clawtilla-connection-agents
                             cmacs-clawtilla-connection))))
           (completing-read "Find (empty to stop): " ids))))
  (cmacs-clawtilla-office-view--set 'focus (unless (string-empty-p agent)
                                             agent)))

(defun cmacs-clawtilla-office-view-dismiss ()
  "Close what is open over the office, or leave it."
  (interactive)
  (unless (cmacs-clawtilla-office--dismiss (current-buffer))
    (quit-window)))

(defun cmacs-clawtilla-office-view--clicked (buffer agent)
  "Open the conversation with AGENT, who was clicked in BUFFER's office.
Called from C, from the main loop, once the frame is over."
  (when (buffer-live-p buffer)
    (let ((conn (buffer-local-value 'cmacs-clawtilla-connection buffer)))
      (cmacs-clawtilla-chat
       conn (or (seq-find (lambda (a) (equal (alist-get 'id a) agent))
                          (cmacs-clawtilla-connection-agents conn))
                agent)))))

(defun cmacs-clawtilla-office-view--tick (buffer)
  "Stop the clock of BUFFER's office once nothing has moved for a while."
  (if (not (and (buffer-live-p buffer)
                (cmacs-clawtilla-office-attached-p buffer)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (cmacs-clawtilla-office-view--stop)))
    (with-current-buffer buffer
      (let* ((visible (get-buffer-window buffer 'visible))
             (state (cmacs-clawtilla-office--state buffer))
             (moving (plist-get state :moving)))
        (when visible (cmacs-clawtilla-office-view--watch-cost state))
        ;; Somebody came in, or left.
        (unless (eql (plist-get state :people)
                     cmacs-clawtilla-office-view--people)
          (setq cmacs-clawtilla-office-view--people (plist-get state :people))
          (force-mode-line-update))
        (when moving
          (setq cmacs-clawtilla-office-view--moved (float-time)))
        (cond
         ((not visible) (cmacs-libregnum-set-animated buffer nil))
         ((< (- (float-time) cmacs-clawtilla-office-view--moved)
             cmacs-clawtilla-office-idle-seconds)
          (cmacs-libregnum-set-animated buffer t cmacs-clawtilla-office-fps))
         (t (cmacs-libregnum-set-animated buffer nil)))))))

(defun cmacs-clawtilla-office-view--stop ()
  "Stop this office's clock."
  (when (timerp cmacs-clawtilla-office-view--timer)
    (cancel-timer cmacs-clawtilla-office-view--timer))
  (setq cmacs-clawtilla-office-view--timer nil))

(defun cmacs-clawtilla-office-view--on-event (conn kind _data)
  "Start the clock of CONN's offices when KIND says somebody may move."
  (when (string-match-p (rx bos (or "office." "agent." "turn." "usage.")) kind)
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and (derived-mode-p 'cmacs-clawtilla-office-view-mode)
                   (eq cmacs-clawtilla-connection conn))
          (setq cmacs-clawtilla-office-view--moved (float-time)))))))

(add-hook 'cmacs-clawtilla-event-hook #'cmacs-clawtilla-office-view--on-event)

(transient-define-prefix cmacs-clawtilla-office-view-menu ()
  "What the drawn office can do."
  ["Office"
   [("m" "2D or 3D" cmacs-clawtilla-office-view-toggle-mode)
    ("z" "zoom" cmacs-clawtilla-office-view-zoom)
    ("u" "where the allowances are" cmacs-clawtilla-office-view-usage)]
   [("o" "find somebody" cmacs-clawtilla-office-view-find)
    ("x" "close what is open" cmacs-clawtilla-office-view-dismiss)]
   ["Camera: WASD or arrows move, q and e turn, f fits, wheel zooms,"
    "right-drag looks.  Click somebody to open their conversation."]])

(defvar cmacs-clawtilla-office-view-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (key cmacs-clawtilla-office-view--keys)
      (define-key map (kbd (car key)) #'cmacs-clawtilla-office-view-key))
    (dolist (key '("S-<right>" "S-<left>" "S-<down>" "S-<up>"))
      (define-key map (kbd key) #'cmacs-clawtilla-office-view-key))
    (define-key map (kbd "m") #'cmacs-clawtilla-office-view-toggle-mode)
    (define-key map (kbd "z") #'cmacs-clawtilla-office-view-zoom)
    (define-key map (kbd "u") #'cmacs-clawtilla-office-view-usage)
    (define-key map (kbd "o") #'cmacs-clawtilla-office-view-find)
    (define-key map (kbd "x") #'cmacs-clawtilla-office-view-dismiss)
    (define-key map (kbd "<escape>") #'cmacs-clawtilla-office-view-dismiss)
    (define-key map (kbd "?") #'cmacs-clawtilla-office-view-menu)
    map)
  "Keymap for `cmacs-clawtilla-office-view-mode'.")

(define-derived-mode cmacs-clawtilla-office-view-mode cmacs-libregnum-mode
  "Clawtilla-Office"
  "Major mode for the drawn office.
\\{cmacs-clawtilla-office-view-mode-map}"
  :group 'cmacs-clawtilla
  ;; The parent's single keys drive a scene this buffer does not have.
  (set-keymap-parent cmacs-clawtilla-office-view-mode-map nil)
  (setq-local mode-line-format
              '("%e" mode-line-front-space mode-line-buffer-identification
                "  "
                (:eval (cmacs-clawtilla-office-view--mode-line))
                "  " (:eval (cmacs-clawtilla-dim "? for what it can do"))))
  (add-hook 'kill-buffer-hook #'cmacs-clawtilla-office-view--stop nil t))

(defun cmacs-clawtilla-office-view--mode-line ()
  "Return what the mode line says about this office."
  (if (not (cmacs-clawtilla-office-attached-p (current-buffer)))
      ""
    (let* ((state (cmacs-clawtilla-office--state (current-buffer)))
           (people (plist-get state :people)))
      (or (plist-get state :status)
          (format "%s  %s" (plist-get state :mode)
                  (if (= people 1) "1 person here"
                    (format "%d people here" people)))))))

(defvar-local cmacs-clawtilla-office-view--handle nil
  "The handle of the link the office drawn here belongs to.")

(defun cmacs-clawtilla-office-view--open (conn &optional agent)
  "Draw the office of CONN, turned to AGENT if given, and return its buffer."
  (let ((buffer (cmacs-clawtilla-buffer
                 conn
                 (format "*clawtilla office: %s*"
                         (or (cmacs-clawtilla-connection-name conn)
                             "fleet")))))
    ;; In its window before it is given a view: the view is the window's
    ;; size, and one made for no window is resized at once.
    (cmacs-clawtilla-display buffer)
    (with-current-buffer buffer
      (unless (derived-mode-p 'cmacs-clawtilla-office-view-mode)
        (cmacs-clawtilla-office-view-mode))
      (setq-local cmacs-clawtilla-connection conn)
      (cmacs-clawtilla-office--set-adapter-directory
       cmacs-clawtilla-office-adapter-directory)
      ;; An office belongs to the link it was attached with: after a
      ;; disconnect and a connect the one here shows a dead daemon.
      (let ((handle (cmacs-clawtilla-connection-handle conn)))
        (unless (and (cmacs-clawtilla-office-attached-p buffer)
                     (eql handle cmacs-clawtilla-office-view--handle))
          (cmacs-clawtilla-office--attach buffer handle)
          (setq cmacs-clawtilla-office-view--handle handle)))
      (dolist (pair (list (cons 'mode cmacs-clawtilla-office-mode)
                          (cons 'zoom cmacs-clawtilla-office-zoom)
                          (cons 'usage cmacs-clawtilla-office-usage)))
        (cmacs-clawtilla-office--set buffer (car pair) (cdr pair)))
      (when agent (cmacs-clawtilla-office--set buffer 'focus agent))
      (setq cmacs-clawtilla-office-view--moved (float-time))
      (cmacs-clawtilla-office-view--stop)
      (setq cmacs-clawtilla-office-view--timer
            (run-at-time 0.5 0.5 #'cmacs-clawtilla-office-view--tick buffer))
      (cmacs-libregnum-set-animated buffer t cmacs-clawtilla-office-fps))
    buffer))

;;;###autoload
(defun cmacs-clawtilla-office-view (&optional conn agent)
  "Draw CONN's office, turned to AGENT if given.
Without a build that can draw it, show who is where in words instead."
  (interactive)
  (let ((conn (or conn (cmacs-clawtilla-current))))
    (if (and (fboundp 'cmacs-clawtilla-office--attach) (display-graphic-p))
        (progn
          (require 'cmacs-libregnum)
          (require 'cmacs-clawtilla-chat)
          (cmacs-clawtilla-office-view--open conn agent))
      (message "This frame cannot draw the office; here is who is where")
      (cmacs-clawtilla-office conn))))

;;;###autoload
(defun cmacs-clawtilla-office (&optional conn)
  "Show who is where in CONN's office, in words."
  (interactive)
  (require 'cmacs-clawtilla-section)
  (declare-function cmacs-clawtilla-section "cmacs-clawtilla-section")
  (declare-function cmacs-clawtilla-section-show-page "cmacs-clawtilla-section")
  (cmacs-clawtilla-section-show-page (or conn (cmacs-clawtilla-current))
                                     "work" "office"))

(when (fboundp 'evil-set-initial-state)
  (declare-function evil-set-initial-state "evil-core")
  (evil-set-initial-state 'cmacs-clawtilla-office-view-mode 'emacs))
(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'cmacs-clawtilla-office-view-mode 'emacs)))

(provide 'cmacs-clawtilla-office-view)

;;; cmacs-clawtilla-office-view.el ends here
