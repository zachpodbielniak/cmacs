;;; cmacs-clawtilla-board.el --- An agent's work as a list, a board or a timeline  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; `task.board' answers everything one agent has in hand: seven columns of
;; cards, a lane for each person on its team, and when each card was in
;; which state.  What a column is, when a card has gone quiet and how a bar
;; is laid out are clawtilla's answers (its board model, compiled in); this
;; file draws them.
;;
;; A live turn publishes a step every few hundred milliseconds.  A step is
;; patched into the board already held rather than asked for again, which
;; is what the GTK client does, and the board is asked for again when an
;; event says a card moved.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-clawtilla-page)

(defcustom cmacs-clawtilla-board-width 48
  "How many characters wide a board's timeline is."
  :type 'natnum
  :group 'cmacs-clawtilla)

(defvar-local cmacs-clawtilla-board--step nil
  "The newest turn step, a plist for the library, not yet in a reply.")

(defun cmacs-clawtilla-board--views ()
  "Return the views' labels, in the library's order."
  (cmacs-clawtilla-ask-parsed "board-views"))

(defun cmacs-clawtilla-board--model ()
  "Return the board this page holds, parsed by the library."
  (apply #'cmacs-clawtilla-ask-parsed "board"
         :reply (cons :json (cmacs-clawtilla-page-text 'board))
         :cells cmacs-clawtilla-board-width
         (and cmacs-clawtilla-board--step
              (list :step (cons :json (json-serialize
                                       cmacs-clawtilla-board--step))))))

(defun cmacs-clawtilla-board--card-lines (card)
  "Return the detail lines of CARD."
  (let ((chips (mapconcat
                (lambda (chip)
                  (propertize (or (alist-get 'text chip) "")
                              'face (cmacs-clawtilla-page-tone-face
                                     (alist-get 'tone chip))))
                (alist-get 'chips card) "  ")))
    (delq nil
          (list (alist-get 'blocks card)
                (alist-get 'note card)
                (let ((parts (delq nil (list (alist-get 'elapsed card)
                                             (alist-get 'cost card)
                                             (alist-get 'repo card)
                                             (alist-get 'ticket card)
                                             (alist-get 'review_wait card)))))
                  (and parts (string-join
                              (seq-remove #'string-empty-p parts) " · ")))
                (and (not (string-empty-p chips)) chips)))))

(defun cmacs-clawtilla-board--insert-card (card)
  "Insert CARD as a row."
  (apply #'cmacs-clawtilla-page-insert-row
         'board-card card
         (concat (propertize (or (alist-get 'state card) "?")
                             'face (cmacs-clawtilla-page-tone-face
                                    (alist-get 'tone card)))
                 "  " (or (alist-get 'title card) "")
                 ;; Quiet: nothing has been heard of it for as long as
                 ;; the daemon calls worth saying.
                 (if (eq t (alist-get 'quiet card))
                     (concat "  " (propertize "quiet" 'face
                                              'cmacs-clawtilla-busy))
                   ""))
         (cmacs-clawtilla-board--card-lines card)))

(defun cmacs-clawtilla-board--draw-header (board)
  "Draw who BOARD is about and what they are doing."
  (let ((header (alist-get 'header board)))
    (insert "  " (propertize (or (alist-get 'name header) "?")
                             'face 'cmacs-clawtilla-agent)
            "  " (propertize (or (alist-get 'state header) "")
                             'face (cmacs-clawtilla-state-face
                                    (alist-get 'state header)))
            (if (alist-get 'activity header)
                (concat "  " (cmacs-clawtilla-dim (alist-get 'activity header)))
              "")
            "\n")
    (dolist (key '(counts current step))
      (let ((text (alist-get key header)))
        (unless (or (null text) (string-empty-p text))
          (insert "      " (cmacs-clawtilla-dim text) "\n"))))
    (insert "\n")))

(defun cmacs-clawtilla-board--draw-list (board)
  "Draw BOARD as one list, every column in order."
  (let ((cards (mapcan (lambda (column)
                         (copy-sequence (alist-get 'cards column)))
                       (alist-get 'columns board))))
    (if (null cards)
        (cmacs-clawtilla-page-insert-note "Nothing in hand")
      (mapc #'cmacs-clawtilla-board--insert-card cards))))

(defun cmacs-clawtilla-board--draw-columns (board)
  "Draw BOARD's columns, each foldable; empty ones are one dim line."
  (dolist (column (alist-get 'columns board))
    (let ((cards (alist-get 'cards column)))
      (if (null cards)
          (insert "  " (cmacs-clawtilla-dim
                        (format "%s  0" (alist-get 'label column)))
                  "\n")
        (cmacs-clawtilla-insert-section
         :type 'board-column :value (alist-get 'id column) :level 0
         :foldable t
         :heading (concat (propertize (alist-get 'label column)
                                      'face 'cmacs-clawtilla-team)
                          "  " (cmacs-clawtilla-dim
                                (number-to-string (length cards))))
         :body (lambda ()
                 (mapc #'cmacs-clawtilla-board--insert-card cards)))))))

(defun cmacs-clawtilla-board--draw-timeline (board)
  "Draw BOARD as bars over its window."
  (let ((bars (alist-get 'bars board)))
    (insert "  "
            (cmacs-clawtilla-dim
             (concat
              (format "%-24s " "")
              (let* ((from (format-time-string
                            "%-d %b %H:%M" (alist-get 'axis_from board)))
                     (to (format-time-string
                          "%-d %b %H:%M" (alist-get 'axis_to board)))
                     (gap (- cmacs-clawtilla-board-width
                             (length from) (length to))))
                (concat from (make-string (max 1 gap) ?\s) to))))
            "\n")
    (if (null bars)
        (cmacs-clawtilla-page-insert-note "Nothing ran in this window")
      (dolist (bar bars)
        (cmacs-clawtilla-page-insert-row
         'board-bar (list (cons 'id (alist-get 'task bar)))
         (concat (truncate-string-to-width
                  (concat (make-string (* 2 (or (alist-get 'depth bar) 0)) ?\s)
                          (or (alist-get 'label bar) ""))
                  22 nil ?\s "…")
                 " "
                 (propertize (or (alist-get 'cells bar) "")
                             'face (cmacs-clawtilla-page-tone-face
                                    (alist-get 'tone bar)))
                 " " (cmacs-clawtilla-dim (or (alist-get 'state bar) ""))))))))

(defun cmacs-clawtilla-board--draw-lanes (board)
  "Draw a lane for each person on BOARD's team."
  (when-let* ((lanes (alist-get 'lanes board)))
    (insert "\n  " (propertize "The team" 'face 'cmacs-clawtilla-team) "\n")
    (dolist (lane lanes)
      (cmacs-clawtilla-page-insert-row
       'board-lane lane
       (concat (propertize (format "%-16s" (or (alist-get 'name lane) "?"))
                           'face 'cmacs-clawtilla-agent)
               " " (propertize (or (alist-get 'state lane) "")
                               'face (cmacs-clawtilla-state-face
                                      (alist-get 'state lane)))
               "  " (cmacs-clawtilla-dim
                     (string-join
                      (seq-remove (lambda (s) (or (null s) (string-empty-p s)))
                                  (list (alist-get 'queue lane)
                                        (alist-get 'activity lane)))
                      " · ")))
       (alist-get 'current lane)
       (alist-get 'step lane)))))

(defun cmacs-clawtilla-board--draw ()
  "Draw the board in the view chosen."
  (let ((board (cmacs-clawtilla-board--model))
        (view (or (cmacs-clawtilla-page-state :view) 1)))
    (if (null board)
        (cmacs-clawtilla-page-insert-note "No board")
      (insert "  "
              (mapconcat #'identity
                         (seq-map-indexed
                          (lambda (label index)
                            (if (= index view)
                                (propertize label 'face 'cmacs-clawtilla-heading)
                              (cmacs-clawtilla-dim label)))
                          (cmacs-clawtilla-board--views))
                         "  |  ")
              "    " (cmacs-clawtilla-dim
                      (format "window: %s" (or (alist-get 'window board) "")))
              "\n\n")
      (cmacs-clawtilla-board--draw-header board)
      (pcase view
        (0 (cmacs-clawtilla-board--draw-list board))
        (2 (cmacs-clawtilla-board--draw-timeline board))
        (_ (cmacs-clawtilla-board--draw-columns board)))
      (cmacs-clawtilla-board--draw-lanes board))))

(defun cmacs-clawtilla-board-next-view ()
  "Show the board's next view: list, board, timeline."
  (interactive)
  (cmacs-clawtilla-page-set-state
   :view (mod (1+ (or (cmacs-clawtilla-page-state :view) 1))
              (max 1 (length (cmacs-clawtilla-board--views)))))
  (cmacs-clawtilla-page--draw))

(defun cmacs-clawtilla-board-window (window)
  "Show what happened in WINDOW: today, or hours or days such as 12h or 7d."
  (interactive (list (completing-read "Window: " '("today" "12h" "48h" "7d"
                                                   "30d"))))
  (cmacs-clawtilla-page-set-state :window window)
  (cmacs-clawtilla-page-load))

(defun cmacs-clawtilla-board-show ()
  "Open the task at point, or the board of the person at point."
  (interactive)
  (let* ((section (cmacs-clawtilla-section-at-point))
         (value (plist-get section :value)))
    (pcase (plist-get section :type)
      ((or 'board-card 'board-bar)
       (cmacs-clawtilla-page-open "task" cmacs-clawtilla-connection nil nil
                                  (alist-get 'id value)))
      ('board-lane (cmacs-clawtilla-board (alist-get 'agent value)
                                          cmacs-clawtilla-connection))
      (_ (user-error "Nothing to open here")))))

(defun cmacs-clawtilla-board-open-ticket ()
  "Open the ticket of the card at point."
  (interactive)
  (browse-url (or (alist-get 'ticket_url (cmacs-clawtilla-page-row 'board-card))
                  (user-error "That card has no ticket"))))

(defun cmacs-clawtilla-board--on-event (kind data)
  "Patch the board for a turn step KIND in DATA."
  (when (equal (cmacs-clawtilla-ask "board-event" :kind kind) "step")
    (setq cmacs-clawtilla-board--step
          (list :kind (or (cmacs-clawtilla-event-detail data 'kind) "")
                :agent (or (cmacs-clawtilla-event-detail data 'agent)
                           (cmacs-clawtilla-event-subject data) "")
                :tool (or (cmacs-clawtilla-event-detail data 'tool) "")
                :text (or (cmacs-clawtilla-event-detail data 'text) "")
                :detail (or (cmacs-clawtilla-event-detail data 'detail) "")
                :failed (if (eq t (cmacs-clawtilla-event-detail data 'failed))
                            t :false)
                :at (truncate (float-time))))
    (when (and cmacs-clawtilla-page--loaded (get-buffer-window nil t))
      (cmacs-clawtilla-page--draw))))

(cmacs-clawtilla-define-page "board"
  :title "Board"
  :needs-agent t
  :fetch `((board "task.board"
                  ,(lambda ()
                     ;; A fresh reply has every step so far in it.
                     (setq cmacs-clawtilla-board--step nil)
                     (cmacs-clawtilla-payload
                      :window (cmacs-clawtilla-page-state :window)
                      :timeline t))))
  :draw #'cmacs-clawtilla-board--draw
  :events (lambda (kind _data)
            (equal (cmacs-clawtilla-ask "board-event" :kind kind) "refresh"))
  :on-event #'cmacs-clawtilla-board--on-event
  :verbs '(("v" "next view" cmacs-clawtilla-board-next-view)
           ("p" "window" cmacs-clawtilla-board-window)
           ("RET" "open the task, or their board" cmacs-clawtilla-board-show)
           ("o" "open its ticket" cmacs-clawtilla-board-open-ticket)))

;;;###autoload
(defun cmacs-clawtilla-board (agent &optional conn)
  "Show AGENT's work on CONN as a list, a board or a timeline."
  (interactive (list (cmacs-clawtilla-read-agent "Whose board? ")))
  (cmacs-clawtilla-page-open "board" conn agent))

(provide 'cmacs-clawtilla-board)

;;; cmacs-clawtilla-board.el ends here
