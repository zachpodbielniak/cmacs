;;; cmacs-clawtilla-face.el --- Agents' generated faces  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; Every agent without a picture has a face: a shape and a colour, the
;; same in every clawtilla client because libclawt draws it
;; (`clawt_face_svg').  The daemon says which (`face', `color_resolved' in
;; `agent.list'); nothing here chooses.
;;
;; The GTK client's faces blink and follow the pointer.  A blink is drawn
;; here as a second picture swapped in for a moment, on the schedule the
;; library gives each agent, and only while a face is in a window.  The
;; eyes follow POINT rather than the pointer: in a list you move through
;; with the keyboard, the row you are on is what there is to look at.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)

(declare-function cmacs-clawtilla-read-agent "cmacs-clawtilla-page")

(defcustom cmacs-clawtilla-face-show t
  "Whether agents' faces are drawn beside their names."
  :type 'boolean
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-face-animate t
  "Whether faces blink and look towards the row point is on."
  :type 'boolean
  :group 'cmacs-clawtilla)

(defcustom cmacs-clawtilla-face-size nil
  "A face's size in a list, in pixels; nil is one line high."
  :type '(choice (const :tag "One line" nil) natnum)
  :group 'cmacs-clawtilla)

(defvar cmacs-clawtilla-face--cache (make-hash-table :test 'equal)
  "Faces already drawn, by id, shape, colour, size, look and lids.")

(defun cmacs-clawtilla-face--available-p ()
  "Return non-nil if this frame can draw a face."
  (and cmacs-clawtilla-face-show
       (display-graphic-p)
       (image-type-available-p 'svg)))

(defun cmacs-clawtilla-face--image (id shape color size &optional look shut)
  "Return the image of agent ID's face, or nil for one drawn as initials.
SHAPE and COLOR are the daemon's.  LOOK is -1, 0 or 1: up, level, down.
SHUT draws it blinking."
  (let ((key (list id shape color size look shut)))
    (with-memoization (gethash key cmacs-clawtilla-face--cache)
      (let ((svg (alist-get 'svg (cmacs-clawtilla-ask-parsed
                                  "face" :id id :face shape :color color
                                  :size size :look (* 100 (or look 0))
                                  :shut (if shut t :false)))))
        (and svg (create-image svg 'svg t :ascent 'center :scale 1.0
                               :width size :height size))))))

(defun cmacs-clawtilla-face-string (agent &optional size)
  "Return AGENT's face as a string to insert, or nil if it has none here.
AGENT is an entry of `agent.list'.  One with a picture of its own keeps
the picture's place: the face is not drawn for it."
  (when (and (cmacs-clawtilla-face--available-p)
             (not (eq t (alist-get 'has_avatar agent)))
             (alist-get 'color_resolved agent))
    (let* ((id (alist-get 'id agent))
           (shape (alist-get 'face agent))
           (color (alist-get 'color_resolved agent))
           (size (or size cmacs-clawtilla-face-size
                     (max 16 (default-line-height))))
           (image (cmacs-clawtilla-face--image id shape color size)))
      (when image
        (propertize "●" 'display image
                    'cmacs-clawtilla-face (list id shape color size)
                    'help-echo (alist-get 'label
                                          (cmacs-clawtilla-ask-parsed
                                           "face" :id id :face shape)))))))


;;;; Blinking and looking.

(defvar cmacs-clawtilla-face--timer nil)

(defun cmacs-clawtilla-face--each (window function)
  "Call FUNCTION with (POSITION FACE) for every face in WINDOW."
  (with-current-buffer (window-buffer window)
    (let ((pos (window-start window))
          (end (window-end window)))
      (while (and pos (< pos end))
        (let ((face (get-text-property pos 'cmacs-clawtilla-face)))
          (when face (funcall function pos face)))
        (setq pos (next-single-property-change
                   pos 'cmacs-clawtilla-face nil end))))))

(defun cmacs-clawtilla-face--set (pos face look shut)
  "Draw FACE at POS looking LOOK, with its eyes SHUT or not."
  (pcase-let ((`(,id ,shape ,color ,size) face))
    (let ((image (cmacs-clawtilla-face--image id shape color size look shut)))
      (when (and image (not (eq image (get-text-property pos 'display))))
        (with-silent-modifications
          (put-text-property
           pos (next-single-property-change pos 'cmacs-clawtilla-face nil
                                            (point-max))
           'display image))))))

(defun cmacs-clawtilla-face--look (pos window)
  "Return where a face at POS of WINDOW looks: towards point's line."
  (let ((line (line-number-at-pos pos))
        (at (line-number-at-pos (window-point window))))
    (cond ((< line at) 1) ((> line at) -1) (t 0))))

(defun cmacs-clawtilla-face--windows ()
  "Return the windows that show a buffer with faces in it."
  (seq-filter (lambda (window)
                (buffer-local-value 'cmacs-clawtilla-face-mode
                                    (window-buffer window)))
              (window-list-1 nil 'no-mini 'visible)))

(defun cmacs-clawtilla-face--tick ()
  "Blink whoever is due and look at point; stop when nothing is on screen."
  (setq cmacs-clawtilla-face--timer nil)
  (let ((windows (and cmacs-clawtilla-face-animate
                      (cmacs-clawtilla-face--windows)))
        (now (truncate (* 1000 (float-time))))
        (next 4000))
    (dolist (window windows)
      (with-current-buffer (window-buffer window)
        (cmacs-clawtilla-face--each
         window
         (lambda (pos face)
           (let* ((due (string-to-number
                        (or (cmacs-clawtilla-ask "face-next-blink"
                                                 :id (car face) :t now)
                            "4000")))
                  ;; A blink is drawn when its moment falls inside this
                  ;; tick; the next tick, 130 ms on, opens the eyes.
                  (shut (< due 130)))
             (setq next (min next (if shut 130 due)))
             (cmacs-clawtilla-face--set
              pos face (cmacs-clawtilla-face--look pos window) shut))))))
    (when windows
      (cmacs-clawtilla-face--arm (/ (max 100 next) 1000.0)))))

(defun cmacs-clawtilla-face--arm (&optional seconds)
  "Run the next tick in SECONDS, unless one is already due sooner."
  (unless cmacs-clawtilla-face--timer
    (setq cmacs-clawtilla-face--timer
          (run-at-time (or seconds 0.1) nil #'cmacs-clawtilla-face--tick))))

(defun cmacs-clawtilla-face--follow ()
  "Turn the faces of this buffer towards point."
  (when (and cmacs-clawtilla-face-animate
             (eq (window-buffer) (current-buffer)))
    (let ((window (selected-window)))
      (cmacs-clawtilla-face--each
       window
       (lambda (pos face)
         (cmacs-clawtilla-face--set
          pos face (cmacs-clawtilla-face--look pos window) nil))))
    (cmacs-clawtilla-face--arm)))

(define-minor-mode cmacs-clawtilla-face-mode
  "Animate the agents' faces drawn in this buffer."
  :group 'cmacs-clawtilla
  (if cmacs-clawtilla-face-mode
      (add-hook 'post-command-hook #'cmacs-clawtilla-face--follow nil t)
    (remove-hook 'post-command-hook #'cmacs-clawtilla-face--follow t)))


;;;; Choosing one.

(defun cmacs-clawtilla-face-shapes ()
  "Return the shapes as completion entries, (LABEL . NAME)."
  (append (mapcar (lambda (shape)
                    (cons (alist-get 'label shape) (alist-get 'name shape)))
                  (cmacs-clawtilla-ask-parsed "face-shapes"))
          '(("Initials" . "initials") ("Automatic" . ""))))

(defun cmacs-clawtilla-face--annotate (choices color)
  "Return an affixation function drawing CHOICES' faces in COLOR."
  (lambda (candidates)
    (mapcar (lambda (candidate)
              (let* ((shape (cdr (assoc candidate choices)))
                     (image (and (cmacs-clawtilla-face--available-p)
                                 (not (member shape '("initials" "")))
                                 (cmacs-clawtilla-face--image
                                  "picker" shape color
                                  (max 16 (default-line-height))))))
                (list candidate
                      (if image (concat (propertize "●" 'display image) " ")
                        "  ")
                      "")))
            candidates)))

(defun cmacs-clawtilla-face-read (&optional color)
  "Read a face shape, drawing each choice in COLOR; return its name."
  (let* ((choices (cmacs-clawtilla-face-shapes))
         (completion-extra-properties
          (list :affixation-function
                (cmacs-clawtilla-face--annotate
                 choices (or color "#8e5cf0")))))
    (cdr (assoc (completing-read "Face: " choices nil t) choices))))

(defun cmacs-clawtilla-face--save (agent face color)
  "Set AGENT's FACE and COLOR, leaving out what is nil."
  (dolist (pair (list (cons "face" face) (cons "color" color)))
    (when (cdr pair)
      (cmacs-clawtilla-request
       (cmacs-clawtilla-current) "agent.set"
       (list (cons 'agent agent) (cons 'key (car pair))
             (cons 'value (cdr pair)))
       (lambda (_data err)
         (message "clawtilla: %s" (or err (format "%s's face changed" agent))))))))

(defun cmacs-clawtilla-face-agent-at-point ()
  "Return the id of the agent point is on, or ask for one."
  (let ((agent (cmacs-clawtilla-value-at-point 'agent)))
    (or (and (consp agent) (alist-get 'id agent))
        (bound-and-true-p cmacs-clawtilla-agent--id)
        (cmacs-clawtilla-read-agent "Whose face? "))))

;;;###autoload
(defun cmacs-clawtilla-face-pick (agent)
  "Choose AGENT's face and its colour."
  (interactive (list (cmacs-clawtilla-face-agent-at-point)))
  (let ((color (read-string "Colour (#rrggbb, empty for automatic): ")))
    (cmacs-clawtilla-face--save
     agent
     (cmacs-clawtilla-face-read (unless (string-empty-p color) color))
     color)))

;;;###autoload
(defun cmacs-clawtilla-face-shuffle (agent)
  "Give AGENT a random face, as a new agent gets."
  (interactive (list (cmacs-clawtilla-face-agent-at-point)))
  (let ((random (cmacs-clawtilla-ask-parsed "face-random")))
    (cmacs-clawtilla-face--save agent (alist-get 'face random)
                                (alist-get 'color random))))

(defun cmacs-clawtilla-face-toggle-animate ()
  "Turn the faces' blinking and looking on or off."
  (interactive)
  (setq cmacs-clawtilla-face-animate (not cmacs-clawtilla-face-animate))
  (when cmacs-clawtilla-face-animate (cmacs-clawtilla-face--arm))
  (message "Faces %s" (if cmacs-clawtilla-face-animate "move" "hold still")))

(provide 'cmacs-clawtilla-face)

;;; cmacs-clawtilla-face.el ends here
