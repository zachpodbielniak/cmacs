;;; cmacs-lattice-game.el --- Games over Matrix -*- lexical-binding: t; -*-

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

;; Chess, Battleship, blackjack and poker against people in a room.  The
;; rules, and the cryptography that hides a fleet and a deck, are
;; lattice's: the daemon says how a game stands and what may be done, and
;; this draws it.  RET on a square, a cell or a line does it.

;;; Code:

(require 'cmacs-lattice-page)
(require 'cmacs-lattice-chat)

(defface cmacs-lattice-game-light
  '((t :background "#f0d9b5" :foreground "black"))
  "A light square, and an empty cell." :group 'cmacs-lattice)
(defface cmacs-lattice-game-dark
  '((t :background "#b58863" :foreground "black"))
  "A dark square." :group 'cmacs-lattice)
(defface cmacs-lattice-game-mark
  '((t :background "#e6c84f" :foreground "black"))
  "The last move and the piece picked up." :group 'cmacs-lattice)
(defface cmacs-lattice-game-target
  '((t :background "#7fb069" :foreground "black"))
  "Where a piece can go." :group 'cmacs-lattice)
(defface cmacs-lattice-game-hit
  '((t :background "#c0392b" :foreground "white"))
  "A ship that was hit, and a king in check." :group 'cmacs-lattice)
(defface cmacs-lattice-game-water
  '((t :background "#2c5d7c" :foreground "white"))
  "The sea." :group 'cmacs-lattice)
(defface cmacs-lattice-game-ship
  '((t :background "#7f8c8d" :foreground "black"))
  "A ship." :group 'cmacs-lattice)
(defface cmacs-lattice-game-red '((t :foreground "#e74c3c"))
  "Hearts and diamonds." :group 'cmacs-lattice)

(defconst cmacs-lattice-game--pieces
  '((?K . "♔") (?Q . "♕") (?R . "♖") (?B . "♗") (?N . "♘") (?P . "♙")
    (?k . "♚") (?q . "♛") (?r . "♜") (?b . "♝") (?n . "♞") (?p . "♟")))

;;;; Asking and telling

(defun cmacs-lattice-game--act (action &optional text number)
  "Do ACTION, with TEXT or NUMBER, in this page's game."
  (let ((buffer (current-buffer)))
    (cmacs-lattice-request
     "play.act" (append (cmacs-lattice-page-get :where)
                        (list :action action :text text :number number))
     (lambda (_result error)
       (cmacs-lattice-page-put buffer :error
                               (and error (plist-get error :message)))
       (cmacs-lattice-page-put buffer :from nil)))))

(defun cmacs-lattice-game--cell (text face action &optional help)
  "Insert TEXT, a square, with FACE; RET on it calls ACTION, if any.
HELP says what the square is."
  (insert (apply #'propertize text 'face face 'help-echo help
                 (when action
                   (list 'cmacs-lattice-do action
                         'mouse-face 'highlight)))))

;;;; Chess

(defun cmacs-lattice-game--board (fen)
  "Return the pieces of FEN, an alist of square name to character."
  (let ((rank 8) (file 0) (board nil))
    (cl-loop for c across (car (split-string fen " "))
             do (cond ((eq c ?/) (cl-decf rank) (setq file 0))
                      ((<= ?1 c ?8) (cl-incf file (- c ?0)))
                      (t (push (cons (format "%c%d" (+ ?a file) rank) c)
                               board)
                         (cl-incf file))))
    board))

(defun cmacs-lattice-game--move (from to legal)
  "Play the move FROM a square TO another, one of LEGAL.
A pawn that arrives asks what it becomes."
  (let ((moves (cl-remove-if-not (lambda (move)
                                   (string-prefix-p (concat from to) move))
                                 legal)))
    (cmacs-lattice-game--act
     "move"
     (if (cdr moves)
         (concat from to
                 (cdr (assoc (completing-read
                              "The pawn becomes: "
                              '("queen" "rook" "bishop" "knight") nil t)
                             '(("queen" . "q") ("rook" . "r")
                               ("bishop" . "b") ("knight" . "n")))))
       (car moves)))))

(defun cmacs-lattice-game--chess (game)
  "Draw GAME, a game of chess."
  (let* ((buffer (current-buffer))
         (fen (or (cmacs-lattice--get 'fen game) ""))
         (board (cmacs-lattice-game--board fen))
         (legal (cmacs-lattice--get 'legal game))
         (last (cmacs-lattice--get 'last_move game))
         (from (cmacs-lattice-page-get :from))
         (white-moves (string-search " w " fen))
         (flip (eql (cmacs-lattice--get 'seat game) 1)))
    (dolist (rank (if flip (number-sequence 1 8) (number-sequence 8 1 -1)))
      (insert (format "   %d " rank))
      (dolist (file (if flip (number-sequence 7 0 -1) (number-sequence 0 7)))
        (let* ((square (format "%c%d" (+ ?a file) rank))
               (piece (cdr (assoc square board)))
               (target (and from (cl-some (lambda (move)
                                            (string-prefix-p
                                             (concat from square) move))
                                          legal)))
               (mine (cl-some (lambda (move) (string-prefix-p square move))
                              legal)))
          (cmacs-lattice-game--cell
           (format " %s " (or (cdr (assq piece cmacs-lattice-game--pieces))
                              (if target "·" " ")))
           (cond (target 'cmacs-lattice-game-target)
                 ((and (cmacs-lattice--get 'check game)
                       (eq piece (if white-moves ?K ?k)))
                  'cmacs-lattice-game-hit)
                 ((or (equal square from)
                      (and last (member square
                                        (list (substring last 0 2)
                                              (substring last 2 4)))))
                  'cmacs-lattice-game-mark)
                 ((= 0 (% (+ file rank) 2)) 'cmacs-lattice-game-light)
                 (t 'cmacs-lattice-game-dark))
           (cond (target
                  (lambda () (cmacs-lattice-game--move from square legal)))
                 (mine
                  (lambda ()
                    (cmacs-lattice-page-put buffer :from
                                            (unless (equal from square)
                                              square)))))
           square)))
      (insert "\n"))
    (insert "     " (mapconcat (lambda (c) (format " %c " c))
                               (if flip "hgfedcba" "abcdefgh") "")
            "\n\n")
    (when-let* ((moves (cmacs-lattice--get 'moves game)))
      (insert "  ")
      (seq-do-indexed (lambda (move i)
                        (when (= 0 (% i 2)) (insert (format "%d. " (1+ (/ i 2)))))
                        (insert move (if (= 11 (% i 12)) "\n  " " ")))
                      moves)
      (insert "\n"))
    (when legal
      (cmacs-lattice-page-button
       "Type a move"
       (lambda ()
         (let ((move (downcase (read-string "Move (e2e4, e7e8q): "))))
           (unless (member move legal)
             (user-error "Not a legal move: %s" move))
           (cmacs-lattice-game--act "move" move)))))))

;;;; Battleship

(defconst cmacs-lattice-game--ships
  '(("carrier" . 5) ("battleship" . 4) ("cruiser" . 3) ("submarine" . 3)
    ("destroyer" . 2))
  "The ships of a fleet, in the order of a layout.")

(defun cmacs-lattice-game--sea (cells &optional fire ships)
  "Insert the sea of CELLS, a list of a hundred states.
RET on a cell nobody shot at calls FIRE with its number.  SHIPS, if
given, is which ship lies on each cell instead, -1 for none."
  (insert "     " (mapconcat (lambda (i) (format "%2d " i))
                             (number-sequence 1 10) "")
          "\n")
  (dotimes (row 10)
    (insert (format "   %c " (+ ?A row)))
    (dotimes (column 10)
      (let* ((at (+ (* 10 row) column))
             (state (if ships (if (>= (nth at ships) 0) "ship" "empty")
                      (nth at cells)))
             (name (format "%c%d" (+ ?A row) (1+ column))))
        (cmacs-lattice-game--cell
         (pcase state
           ("miss" " • ") ("hit" " ✕ ") ("sunk" " ✖ ") ("ship" " ■ ")
           ("pending" " … ") (_ " ~ "))
         (pcase state
           ((or "hit" "sunk") 'cmacs-lattice-game-hit)
           ("ship" 'cmacs-lattice-game-ship)
           (_ 'cmacs-lattice-game-water))
         (and fire (equal state "empty") (lambda () (funcall fire at)))
         (format "%s, %s" name state))))
    (insert "\n")))

(defun cmacs-lattice-game--read-fleet ()
  "Ask where each ship goes and return the layout."
  (mapconcat
   (lambda (ship)
     (let (answer)
       (while (not (string-match
                    "\\`\\([a-j]\\)\\([1-9]\\|10\\) *\\([hv]\\)\\'"
                    (setq answer
                          (downcase
                           (read-string
                            (format "The %s, %d long, like a1 h or c4 v: "
                                    (car ship) (cdr ship))))))))
       (format "%d,%s"
               (+ (* 10 (- (aref (match-string 1 answer) 0) ?a))
                  (1- (string-to-number (match-string 2 answer))))
               (match-string 3 answer))))
   cmacs-lattice-game--ships ";"))

(defun cmacs-lattice-game--shuffle ()
  "Ask the daemon for a random fleet to look at."
  (let ((buffer (current-buffer)))
    (cmacs-lattice-request
     "play.layout" (cmacs-lattice-page-get :where)
     (lambda (result error)
       (if error (cmacs-lattice-page-put buffer :error
                                         (plist-get error :message))
         (cmacs-lattice-page-put buffer :fleet result))))))

(defun cmacs-lattice-game--battleship (game)
  "Draw GAME, a game of Battleship."
  (let* ((seat (cmacs-lattice--get 'seat game))
         (seas (cmacs-lattice--get 'seas game))
         (left (cmacs-lattice--get 'ships_left game))
         (fleet (cmacs-lattice-page-get :fleet))
         (turn (cmacs-lattice--get 'own_turn game)))
    (cond
     ((cmacs-lattice--get 'needs_layout game)
      (unless (or fleet (cmacs-lattice-page-get :asked))
        (setq cmacs-lattice-page--data
              (plist-put cmacs-lattice-page--data :asked t))
        (cmacs-lattice-game--shuffle))
      (when fleet
        (insert "  Your fleet:\n")
        (cmacs-lattice-game--sea nil nil (cmacs-lattice--get 'ships fleet))
        (insert "\n")
        (cmacs-lattice-page-button
         "Place it" (lambda ()
                      (cmacs-lattice-game--act
                       "place" (cmacs-lattice--get 'layout fleet)))))
      (cmacs-lattice-page-button "Another one" #'cmacs-lattice-game--shuffle)
      (cmacs-lattice-page-button
       "Place each ship yourself"
       (lambda () (cmacs-lattice-game--act
                   "place" (cmacs-lattice-game--read-fleet)))))
     (t
      (dolist (which (if (eql seat 1) '(0 1) '(1 0)))
        (insert (format "  %s, %d ships left:\n"
                        (if (and (>= seat 0) (= which seat)) "Your sea"
                          (format "The sea of %s"
                                  (cmacs-lattice--one-line
                                   (cmacs-lattice--get
                                    'name (nth which (cmacs-lattice--get
                                                      'players game))))))
                        (or (nth which left) 0)))
        (cmacs-lattice-game--sea
         (nth which seas)
         (and turn (/= which seat)
              (lambda (at) (cmacs-lattice-game--act "fire" nil at))))
        (insert "\n"))))))

;;;; Cards

(defun cmacs-lattice-game--cards (cards)
  "Return CARDS as text; one that is face down is a back."
  (mapconcat (lambda (card)
               (let ((name (cmacs-lattice--get 'name card)))
                 (cond ((null name) "[??]")
                       ((cmacs-lattice--get 'red card)
                        (propertize (format "[%s]" name)
                                    'face 'cmacs-lattice-game-red))
                       (t (format "[%s]" name)))))
             cards " "))

(defun cmacs-lattice-game--table (game)
  "Draw GAME, a card table."
  (let ((actions (cmacs-lattice--get 'actions game))
        (call (or (cmacs-lattice--get 'to_call game) 0))
        (turn (cmacs-lattice--get 'turn game))
        (poker (equal (cmacs-lattice--get 'game game) "poker")))
    (insert (format "  Hand %d%s\n\n" (or (cmacs-lattice--get 'hand game) 0)
                    (if poker (format ", pot %d"
                                      (or (cmacs-lattice--get 'pot game) 0))
                      "")))
    (insert "  " (string-pad (if poker "The board" "The dealer") 18)
            (cmacs-lattice-game--cards (cmacs-lattice--get 'table game))
            "\n\n")
    (seq-mapn
     (lambda (player seat i)
       (insert (if (eql i turn) "▶ " "  ")
               (string-pad (truncate-string-to-width
                            (cmacs-lattice--one-line
                             (cmacs-lattice--get 'name player))
                            16)
                           18)
               (string-pad (cmacs-lattice-game--cards
                            (cmacs-lattice--get 'cards seat))
                           30)
               (format "%5d chips" (or (cmacs-lattice--get 'chips seat) 0))
               (let ((bet (or (cmacs-lattice--get 'bet seat) 0)))
                 (if (> bet 0) (format ", bet %d" bet) ""))
               (if (and poker (eql i (cmacs-lattice--get 'button game)))
                   ", dealer" "")
               (if-let* ((note (cmacs-lattice--get 'note seat)))
                   (concat ", " (cmacs-lattice--one-line note)) "")
               ;; the deal was checked again with every key shown
               (if (< (or (cmacs-lattice--get 'audit seat) 0) 0)
                   (propertize ", the last deal did not check out"
                               'face 'cmacs-lattice-warning)
                 "")
               "\n"))
     (cmacs-lattice--get 'players game) (cmacs-lattice--get 'seats game)
     (number-sequence 0 (length (cmacs-lattice--get 'players game))))
    (insert "\n")
    (dolist (action actions)
      (cmacs-lattice-page-button
       (pcase action
         ("call" (format "Call %d" call))
         ("all-in" "Go all in")
         ("raise" (if poker "Raise" "Bet"))
         (_ (capitalize action)))
       (lambda ()
         (cond
          ((equal action "raise")
           (let ((least (or (cmacs-lattice--get 'min_raise game) 0)))
             (cmacs-lattice-game--act
              action nil
              (max 0 (read-number (if poker "Raise to: " "Bet: ") least)))))
          ((or (not (member action '("fold" "all-in")))
               (y-or-n-p (format "%s? " (capitalize action))))
           (cmacs-lattice-game--act action))))))))

;;;; The page

(defun cmacs-lattice-game--draw ()
  "Draw the game of this page."
  (let* ((game (cmacs-lattice-page-get :game))
         (state (cmacs-lattice--get 'state game))
         (seat (or (cmacs-lattice--get 'seat game) 0))
         (joined (cmacs-lattice--get
                  'joined (and (>= seat 0)
                               (nth seat (cmacs-lattice--get 'players game))))))
    (if (null game) (cmacs-lattice-page-note "Asking for the game…")
      (cmacs-lattice-page-heading
       (format "%s: %s" (cmacs-lattice--get 'title game)
               (mapconcat (lambda (player)
                            (cmacs-lattice--one-line
                             (cmacs-lattice--get 'name player)))
                          (cmacs-lattice--get 'players game) ", ")))
      (insert "  " (propertize
                    (cmacs-lattice--one-line (cmacs-lattice--get 'status game))
                    'face (if (cmacs-lattice--get 'own_turn game) 'bold
                            'default))
              (if (cmacs-lattice--get 'busy game) " …" "") "\n")
      (when-let* ((result (cmacs-lattice--get 'result game)))
        (unless (equal result (cmacs-lattice--get 'status game))
          (insert "  " (cmacs-lattice--one-line result) "\n")))
      (insert "\n")
      (when (and (equal state "waiting") (>= seat 0) (not joined))
        (cmacs-lattice-page-button
         "Play" (lambda () (cmacs-lattice-game--act "join")))
        (cmacs-lattice-page-button
         "Decline" (lambda () (cmacs-lattice-game--act "decline"))))
      (when (member state '("playing" "finished"))
        (pcase (cmacs-lattice--get 'game game)
          ("chess" (cmacs-lattice-game--chess game))
          ("battleship" (cmacs-lattice-game--battleship game))
          (_ (cmacs-lattice-game--table game))))
      (when (and (equal state "playing") (>= seat 0))
        (insert "\n")
        (cmacs-lattice-page-button
         (if (member (cmacs-lattice--get 'game game) '("chess" "battleship"))
             "Resign" "Leave the table")
         (lambda ()
           (when (yes-or-no-p "Give up this game? ")
             (cmacs-lattice-game--act "resign"))))))))

(defun cmacs-lattice-game-open (event-id)
  "Show the game EVENT-ID of this room."
  (let ((where (list :account cmacs-lattice-chat--account
                     :room cmacs-lattice-chat--room :event_id event-id)))
    ;; one game at a time: the page is used again
    (when-let* ((old (get-buffer "*lattice game*"))) (kill-buffer old))
    (with-current-buffer
        (cmacs-lattice-page
         "game" #'cmacs-lattice-game--draw
         :account cmacs-lattice-chat--account
         :data (list :where where)
         :events
         `(("play.changed"
            . ,(lambda (params)
                 (let ((game (cmacs-lattice--get 'game params)))
                   (when (equal event-id (cmacs-lattice--get 'event_id game))
                     (setq cmacs-lattice-page--data
                           (plist-put cmacs-lattice-page--data :game
                                      game)))))))
         :open (lambda ()
                 (apply #'cmacs-lattice-page-ask :game "play.open"
                        :room (plist-get where :room)
                        (list :event_id event-id)))
         :show #'pop-to-buffer)
      (add-hook 'kill-buffer-hook
                (lambda ()
                  (when (cmacs-lattice-connected-p)
                    (cmacs-lattice-request "play.close" where #'ignore)))
                nil t))))

(provide 'cmacs-lattice-game)
;;; cmacs-lattice-game.el ends here
