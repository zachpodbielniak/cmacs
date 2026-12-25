;;; cmacs-lattice-tests.el --- The Matrix client -*- lexical-binding: t; -*-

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

;; The client against a daemon played by this Emacs, on a socket of its
;; own in a temporary directory: never the user's daemon.

;;; Code:

(defvar evil-state)
(defvar doom-localleader-key)
(defvar doom-localleader-alt-key)
(declare-function evil-local-mode "evil-core" (&optional arg))
(declare-function evil-normal-state "evil-states" (&optional arg))
(declare-function evil-get-auxiliary-keymap "evil-core"
                  (map state &optional create ignore-parent))
(declare-function evil-snipe-local-mode "evil-snipe" (&optional arg))

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-lattice nil t)
(require 'cmacs-lattice-rooms nil t)
(require 'cmacs-lattice-chat nil t)

(defvar cmacs-lattice-test--asked nil "Requests the daemon got.")
(defvar cmacs-lattice-test--answers nil "Method to an answer or function.")
(defvar cmacs-lattice-test--peer nil "The client's end at the daemon.")
(defvar cmacs-lattice-test--partial "")

(defun cmacs-lattice-test--wait (predicate)
  "Run the main loop until PREDICATE holds; fail after ten seconds."
  (let ((end (+ (float-time) 10)))
    (while (and (not (funcall predicate)) (< (float-time) end))
      (accept-process-output nil 0.01))
    (should (funcall predicate))))

(defun cmacs-lattice-test--say (object)
  "Send OBJECT to the client."
  (process-send-string cmacs-lattice-test--peer
                       (concat (encode-coding-string
                                (json-serialize object :false-object :false)
                                'utf-8)
                               "\n")))

(defun cmacs-lattice-test--event (method params)
  "Send the event METHOD with PARAMS."
  (cmacs-lattice-test--say `((jsonrpc . "2.0") (method . ,method)
                             (params . ,params))))

(defun cmacs-lattice-test--take (process text)
  "The daemon's side: answer the requests in TEXT from PROCESS."
  (setq cmacs-lattice-test--peer process)
  (let ((lines (split-string (concat cmacs-lattice-test--partial text)
                             "\n")))
    (setq cmacs-lattice-test--partial (car (last lines)))
    (dolist (line (butlast lines))
      (let* ((message (json-parse-string (decode-coding-string line 'utf-8)
                                         :object-type 'alist
                                         :array-type 'list
                                         :false-object nil))
             (method (alist-get 'method message))
             (answer (alist-get method cmacs-lattice-test--answers
                                nil nil #'equal)))
        (push message cmacs-lattice-test--asked)
        (when (functionp answer)
          (setq answer (funcall answer (alist-get 'params message))))
        (when method
          (cmacs-lattice-test--say
           `((jsonrpc . "2.0") (id . ,(alist-get 'id message))
             ,(if (eq (car-safe answer) :error) `(error . ,(cdr answer))
                `(result . ,(or answer (make-hash-table)))))))))))

(defun cmacs-lattice-test--params (method)
  "Return the parameters of the last request for METHOD, or nil."
  (alist-get 'params
             (cl-find method cmacs-lattice-test--asked :test #'equal
                      :key (lambda (m) (alist-get 'method m)))))

(defconst cmacs-lattice-test--hello
  '((protocol . 1) (loaded . t) (active . "@me:x")
    (accounts . [((user_id . "@me:x") (sync_state . "online"))])))

(defmacro cmacs-lattice-test--with (answers &rest body)
  "Run BODY connected to a daemon that gives ANSWERS."
  (declare (indent 1) (debug t))
  `(progn
     (skip-unless (fboundp 'cmacs-lattice--open))
     (let* ((socket-dir (make-temp-file "cl" t))
            (cmacs-lattice-socket (expand-file-name "s" socket-dir))
            (cmacs-lattice-start-daemon nil)
            (cmacs-lattice-send-typing nil)
            (cmacs-lattice-test--asked nil)
            (cmacs-lattice-test--partial "")
            (cmacs-lattice-test--answers
             (append ,answers
                     (list (cons "hello" cmacs-lattice-test--hello))))
            (server (make-network-process
                     :name "lattice-test" :server t :family 'local
                     :service cmacs-lattice-socket :coding 'binary
                     :noquery t :filter #'cmacs-lattice-test--take)))
       (unwind-protect
           (progn
             (cmacs-lattice--ensure)
             (cmacs-lattice-test--wait #'cmacs-lattice-connected-p)
             ,@body)
         (cmacs-lattice-disconnect)
         (dolist (buffer (cmacs-lattice-chat--buffers nil nil))
           (kill-buffer buffer))
         (clrhash cmacs-lattice--rooms)
         (delete-process server)
         (when (process-live-p cmacs-lattice-test--peer)
           (delete-process cmacs-lattice-test--peer))
         (delete-directory socket-dir t)))))

(defun cmacs-lattice-test--open (&rest changes)
  "Open room !r with CHANGES; return its buffer."
  (let ((buffer (cmacs-lattice-open-room "!r:x")))
    (cmacs-lattice-test--wait
     (lambda () (cmacs-lattice-test--params "timeline.open")))
    (when changes (apply #'cmacs-lattice-test--changes buffer changes))
    buffer))

(defun cmacs-lattice-test--changes (buffer &rest changes)
  "Send CHANGES and wait until BUFFER has them."
  (cmacs-lattice-test--event
   "timeline.changes"
   `((account . "@me:x") (room . "!r:x") (older . :false)
     (changes . ,(vconcat changes))))
  ;; a typing notice after them says they were taken
  (let ((mark (format "mark %s" (random))))
    (cmacs-lattice-test--event "room.typing"
                               `((account . "@me:x") (room . "!r:x")
                                 (label . ,mark)))
    (with-current-buffer buffer
      (cmacs-lattice-test--wait
       (lambda () (equal cmacs-lattice-chat--typing mark))))))

(defun cmacs-lattice-test--message (id sender body &rest more)
  "Return the change that appends ID by SENDER, saying BODY, with MORE."
  `((op . "append")
    (event (event_id . ,id) (sender . ,sender) (body . ,body)
           (timestamp_ms . 1000000) (encrypted . t) ,@more)))

(defun cmacs-lattice-test--shown (buffer)
  "Return the messages BUFFER shows."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) cmacs-lattice-chat--input)))

(ert-deftest cmacs-lattice-test-rooms ()
  "Rooms come, change and go; the list groups them."
  (cmacs-lattice-test--with nil
    (cmacs-lattice-test--event
     "rooms.changed"
     '((account . "@me:x")
       (rooms . [((room_id . "!r:x") (name . "One\nline\u202e")
                  (unread_count . 3) (flags . ["encrypted"]))
                 ((room_id . "!d:x") (name . "Ann")
                  (flags . ["dm"]))])))
    (cmacs-lattice-test--wait (lambda () (cmacs-lattice-room "!d:x")))
    (cmacs-lattice-rooms)
    (with-current-buffer cmacs-lattice-rooms--buffer
      (let ((text (buffer-string)))
        (should (string-match-p "People (1)\n.*Ann" text))
        (should (string-match-p "Rooms (1)\n.*One line .*3" text))
        (should-not (string-search "\u202e" text))))
    (cmacs-lattice-test--event "rooms.changed"
                               '((account . "@me:x") (rooms . [])
                                 (all . ["!r:x"])))
    (cmacs-lattice-test--wait
     (lambda () (not (cmacs-lattice-room "!d:x"))))
    (should (cmacs-lattice-room "!r:x"))
    (kill-buffer cmacs-lattice-rooms--buffer)))

(ert-deftest cmacs-lattice-test-relations-in-any-order ()
  "Edits and deletions work before and after their message."
  (cmacs-lattice-test--with nil
    (let ((buffer
           (cmacs-lattice-test--open
            (cmacs-lattice-test--message "$e" "@a:x" "second"
                                         '(relation . "replace")
                                         '(relates_to . "$m"))
            (cmacs-lattice-test--message "$m" "@a:x" "first")
            (cmacs-lattice-test--message "$d" "@a:x" nil
                                         '(relation . "redaction")
                                         '(relates_to . "$gone"))
            (cmacs-lattice-test--message "$gone" "@a:x" "secret"))))
      (let ((shown (cmacs-lattice-test--shown buffer)))
        (should (string-search "second (edited)" shown))
        (should-not (string-search "first" shown))
        (should (string-search "(deleted)" shown))
        (should-not (string-search "secret" shown))))))

(ert-deftest cmacs-lattice-test-edit-by-another ()
  "Nobody edits somebody else's message."
  (cmacs-lattice-test--with nil
    (let ((shown (cmacs-lattice-test--shown
                  (cmacs-lattice-test--open
                   (cmacs-lattice-test--message "$m" "@a:x" "mine")
                   (cmacs-lattice-test--message
                    "$e" "@evil:x" "forged" '(relation . "replace")
                    '(relates_to . "$m"))))))
      (should (string-search "mine" shown))
      (should-not (string-search "forged" shown)))))

(ert-deftest cmacs-lattice-test-reaction-taken-back ()
  "A reaction that goes and comes again counts once."
  (cmacs-lattice-test--with nil
    (let* ((reaction (cmacs-lattice-test--message
                      "$r" "@a:x" nil '(relation . "annotation")
                      '(relates_to . "$m") '(reaction_key . "+")))
           (gone (cmacs-lattice-test--message
                  nil nil nil '(relation . "redaction")
                  '(relates_to . "$r")))
           (buffer (cmacs-lattice-test--open
                    (cmacs-lattice-test--message "$m" "@a:x" "text")
                    reaction gone reaction)))
      (should (string-search "+ 1" (cmacs-lattice-test--shown buffer)))
      (cmacs-lattice-test--changes buffer gone)
      (should-not (string-search "+ 1"
                                 (cmacs-lattice-test--shown buffer))))))

(ert-deftest cmacs-lattice-test-strangers-text ()
  "HTML fetches nothing and shows no control characters."
  (cmacs-lattice-test--with nil
    (cl-letf (((symbol-function 'url-queue-retrieve)
               (lambda (&rest _) (ert-fail "fetched")))
              ((symbol-function 'url-retrieve)
               (lambda (&rest _) (ert-fail "fetched"))))
      (let ((shown (cmacs-lattice-test--shown
                    (cmacs-lattice-test--open
                     (cmacs-lattice-test--message
                      "$m" "@a:x" "x"
                      '(formatted_body
                        . "<b>bold</b><img src=\"https://evil/x.png\">"))
                     (cmacs-lattice-test--message
                      "$n" "@a:x" "a\u202eb\e[31mc")))))
        (should (string-search "bold" shown))
        (should (string-search "ab[31mc" shown))))))

(ert-deftest cmacs-lattice-test-input-survives ()
  "Messages that come leave the input, point and undo alone."
  (cmacs-lattice-test--with nil
    (let ((buffer (cmacs-lattice-test--open
                   (cmacs-lattice-test--message "$m" "@a:x" "one"))))
      (with-current-buffer buffer
        (buffer-enable-undo)
        (goto-char (point-max))
        (insert "half")
        (undo-boundary)
        (insert " written")
        (undo-boundary)
        (cmacs-lattice-test--changes
         buffer (cmacs-lattice-test--message "$n" "@b:x" "two"))
        (should (equal (cmacs-lattice-chat--input-string) "half written"))
        (should (= (point) (point-max)))
        (primitive-undo 1 (if (car buffer-undo-list) buffer-undo-list
                            (cdr buffer-undo-list)))
        (should (equal (cmacs-lattice-chat--input-string) "half"))
        (should (string-search "two" (cmacs-lattice-test--shown buffer)))
        (goto-char (point-min))
        (should-error (insert "x") :type 'text-read-only)))))

(ert-deftest cmacs-lattice-test-unverified-gate ()
  "What nobody verified is sent to only after a yes, for exactly that."
  (let ((accepted nil) (question nil) (yes nil))
    (cmacs-lattice-test--with
        (list (cons "chat.text"
                    (lambda (_)
                      (unless accepted
                        '(:error (code . -33011)
                                 (message . "Bob has 1 session")))))
              (cons "chat.accept_unverified"
                    (lambda (params)
                      (setq accepted (alist-get 'unverified params))
                      nil)))
      (cl-letf (((symbol-function 'yes-or-no-p)
                 (lambda (prompt) (setq question prompt) yes)))
        (with-current-buffer (cmacs-lattice-test--open)
          (goto-char (point-max))
          (insert "psst")
          (cmacs-lattice-chat-send)
          (cmacs-lattice-test--wait
           (lambda () (equal (cmacs-lattice-chat--input-string) "psst")))
          (should (string-search "Bob has 1 session" question))
          (should-not accepted)
          (setq yes t cmacs-lattice-test--asked nil)
          (goto-char (point-max))
          (cmacs-lattice-chat-send)
          (cmacs-lattice-test--wait
           (lambda ()
             (and accepted
                  (= 2 (cl-count "chat.text" cmacs-lattice-test--asked
                                 :test #'equal
                                 :key (lambda (m)
                                        (alist-get 'method m)))))))
          (should (equal accepted "Bob has 1 session")))))))

(ert-deftest cmacs-lattice-test-passphrase ()
  "The passphrase goes to the daemon; a quit cancels."
  (cmacs-lattice-test--with nil
    (let ((answer (lambda (&rest _) (copy-sequence "open sesame"))))
      (cl-letf (((symbol-function 'read-passwd)
                 (lambda (&rest args) (apply answer args))))
        (cmacs-lattice-test--say '((jsonrpc . "2.0") (id . 71)
                                   (method . "passphrase.ask")
                                   (params (title . "Unlock"))))
        (let ((reply (lambda (id)
                       (cl-find id cmacs-lattice-test--asked
                                :key (lambda (m)
                                       (and (not (alist-get 'method m))
                                            (alist-get 'id m)))))))
          (cmacs-lattice-test--wait (lambda () (funcall reply 71)))
          (should (equal (alist-get 'passphrase
                                    (alist-get 'result (funcall reply 71)))
                         "open sesame"))
          (setq answer (lambda (&rest _) (signal 'quit nil)))
          (cmacs-lattice-test--say '((jsonrpc . "2.0") (id . 72)
                                     (method . "passphrase.ask")
                                     (params (title . "Unlock"))))
          (cmacs-lattice-test--wait (lambda () (funcall reply 72)))
          (should (alist-get 'error (funcall reply 72))))))))

(ert-deftest cmacs-lattice-test-lost-connection ()
  "A daemon that goes fails what waits, and is found again."
  (cmacs-lattice-test--with nil
    (let ((failed nil) (cmacs-lattice--delay 0.05))
      (setq cmacs-lattice-test--answers
            (cons (cons "slow" (lambda (_)
                                 (delete-process cmacs-lattice-test--peer)
                                 nil))
                  cmacs-lattice-test--answers))
      (cl-letf (((symbol-function 'cmacs-lattice-test--say)
                 (let ((say (symbol-function 'cmacs-lattice-test--say)))
                   (lambda (object)
                     (when (process-live-p cmacs-lattice-test--peer)
                       (funcall say object))))))
        (cmacs-lattice-request "slow" nil
                               (lambda (_ error) (setq failed error)))
        (cmacs-lattice-test--wait (lambda () failed))
        (cmacs-lattice-test--wait #'cmacs-lattice-connected-p)))))

(ert-deftest cmacs-lattice-test-not-a-socket ()
  "Something else in the socket's place is refused, without a signal."
  (skip-unless (fboundp 'cmacs-lattice--open))
  (let* ((file (make-temp-file "cl")) (why nil)
         (cmacs-lattice--state-function
          (lambda (_handle _state reason) (setq why reason))))
    (unwind-protect
        (let ((handle (cmacs-lattice--open file)))
          (should-not why)
          (cmacs-lattice-test--wait (lambda () why))
          (should (string-search "not this user's" why))
          (should-not (cmacs-lattice--open-p handle))
          (should-not (cmacs-lattice--send handle "{}")))
      (delete-file file))))

(ert-deftest cmacs-lattice-test-one-line-only ()
  "A newline cannot smuggle in a second message."
  (skip-unless (fboundp 'cmacs-lattice--open))
  (should-error (cmacs-lattice--send 0 "{}\n{}")))

(ert-deftest cmacs-lattice-test-old-lattice ()
  "A lattice without a daemon is never told to start one."
  (skip-unless (fboundp 'cmacs-lattice--open))
  (let* ((dir (make-temp-file "cl" t))
         (log (expand-file-name "log" dir))
         (cmacs-lattice-program (expand-file-name "lattice" dir))
         (cmacs-lattice-socket (expand-file-name "s" dir))
         (cmacs-lattice-start-daemon t))
    (unwind-protect
        (progn
          (write-region (format "#!/bin/sh\necho \"$@\" >> '%s'\necho 'lattice 0.51.6 (abc)'\n" log)
                        nil cmacs-lattice-program nil 'quiet)
          (set-file-modes cmacs-lattice-program #o700)
          (cmacs-lattice--ensure)
          (cmacs-lattice-test--wait
           (lambda () (string-search "0.53.0 is needed"
                                     (or cmacs-lattice--problem ""))))
          (should (equal (with-temp-buffer (insert-file-contents log)
                                           (buffer-string))
                         "--version\n")))
      (cmacs-lattice-disconnect)
      (delete-directory dir t))))

(ert-deftest cmacs-lattice-test-hidden-from-models ()
  "Decrypted messages are not offered to a model as what is on screen."
  (require 'cmacs-ai-view)
  (should (memq 'cmacs-lattice-chat-mode cmacs-ai-view-exclude-modes))
  (should (memq 'cmacs-lattice-rooms-mode cmacs-ai-view-exclude-modes)))

;;;; Writing

(defun cmacs-lattice-test--methods ()
  "Return the methods the daemon was asked, the first first."
  (nreverse (delq nil (mapcar (lambda (m) (alist-get 'method m))
                              cmacs-lattice-test--asked))))

(defmacro cmacs-lattice-test--writing (&rest body)
  "Run BODY in a room with one message, selected in a window."
  (declare (indent 0) (debug t))
  `(cmacs-lattice-test--with nil
     (let ((buffer (cmacs-lattice-test--open
                    (cmacs-lattice-test--message "$m" "@a:x" "hello"))))
       (switch-to-buffer buffer)
       (buffer-enable-undo)
       (goto-char (point-max))
       (setq cmacs-lattice-test--asked nil)
       ,@body)))

(ert-deftest cmacs-lattice-test-return-never-sends ()
  "RET is a new line; C-c C-c sends; C-c C-k clears."
  (cmacs-lattice-test--writing
    (execute-kbd-macro (kbd "a RET b"))
    (should (equal (cmacs-lattice-chat--input-string) "a\nb"))
    (goto-char (point-min))
    (search-forward "hello")
    (execute-kbd-macro (kbd "RET"))
    (should-not (member "chat.text" (cmacs-lattice-test--methods)))
    (goto-char (point-max))
    (execute-kbd-macro (kbd "C-c C-k"))
    (should (equal (cmacs-lattice-chat--input-string) ""))
    (execute-kbd-macro (kbd "h i C-c C-c"))
    (should (equal (cmacs-lattice-chat--input-string) ""))
    (cmacs-lattice-test--wait
     (lambda () (equal "hi" (alist-get 'text (cmacs-lattice-test--params
                                              "chat.text")))))))

(ert-deftest cmacs-lattice-test-files ()
  "Files are sent with the text; a broken chip is no file."
  (let* ((dir (make-temp-file "cl" t))
         (one (expand-file-name "one two.txt" dir))
         (two (expand-file-name "b.txt" dir)))
    (unwind-protect
        (progn
          (write-region "x" nil one nil 'quiet)
          (write-region "y" nil two nil 'quiet)
          (cmacs-lattice-test--writing
            ;; alone: the text is its caption
            (insert "look ")
            (cmacs-lattice-chat-attach one)
            (cmacs-lattice-chat-send)
            (cmacs-lattice-test--wait
             (lambda () (cmacs-lattice-test--params "chat.attach")))
            (should (equal (alist-get 'path (cmacs-lattice-test--params
                                             "chat.attach"))
                           one))
            (should (equal (string-trim
                            (alist-get 'caption (cmacs-lattice-test--params
                                                 "chat.attach")))
                           "look"))
            (should-not (cmacs-lattice-test--params "chat.text"))
            ;; two: the text, then both in order
            (setq cmacs-lattice-test--asked nil)
            (insert "both ")
            (cmacs-lattice-chat-attach (expand-file-name "*.txt" dir))
            (cmacs-lattice-chat-send)
            (cmacs-lattice-test--wait
             (lambda () (equal (cl-remove-if-not
                                (lambda (m) (string-prefix-p "chat." m))
                                (cmacs-lattice-test--methods))
                               '("chat.text" "chat.attach" "chat.attach"))))
            ;; deleting a part deletes it, and undo brings it back
            (cmacs-lattice-chat-attach two)
            (should (cdr (cmacs-lattice-chat--written)))
            (undo-boundary)
            (goto-char (- (point) 2))
            (delete-char -1)
            (should-not (cdr (cmacs-lattice-chat--written)))
            (should-not (string-search "b.txt"
                                       (cmacs-lattice-chat--input-string)))
            (undo-boundary)
            (setq last-command nil)
            (undo-only)
            (should (equal (cdr (cmacs-lattice-chat--written)) (list two)))
            (should-error (cmacs-lattice-chat-attach dir) :type 'user-error)))
      (delete-directory dir t))))

(ert-deftest cmacs-lattice-test-file-not-sent-comes-back ()
  "What the daemon refuses is at the prompt again, files as well."
  (let ((file (make-temp-file "cl")))
    (unwind-protect
        (cmacs-lattice-test--writing
          (push (cons "chat.attach" '(:error (code . -33000)
                                             (message . "no")))
                cmacs-lattice-test--answers)
          (insert "see ")
          (cmacs-lattice-chat-attach file)
          (cmacs-lattice-chat-send)
          (cmacs-lattice-test--wait
           (lambda () (cdr (cmacs-lattice-chat--written))))
          (should (equal (cdr (cmacs-lattice-chat--written)) (list file)))
          (should (string-search "see" (car (cmacs-lattice-chat--written)))))
      (delete-file file))))

(ert-deftest cmacs-lattice-test-paste-picture ()
  "A picture in the clipboard becomes a private file in the message."
  (cmacs-lattice-test--writing
    (cl-letf (((symbol-function 'display-graphic-p) #'always)
              ((symbol-function 'gui-get-selection)
               (lambda (_ type)
                 (pcase type
                   ('TARGETS [TARGETS image/png])
                   ('image/png (unibyte-string 137 80 78 71))))))
      (cmacs-lattice-chat-paste))
    (let ((file (cadr (cmacs-lattice-chat--written))))
      (should (string-suffix-p ".png" file))
      (should (= (file-modes file) #o600))
      (should (= (file-modes (file-name-directory file)) #o700))
      (cmacs-lattice-chat--forget-scratch)
      (should-not (file-exists-p file)))))

(ert-deftest cmacs-lattice-test-code-fence ()
  "Text with backquotes cannot end its own block."
  (cmacs-lattice-test--writing
    (cmacs-lattice-chat--insert-code "a\n```\nb" "sh")
    (should (string-prefix-p "````sh\na\n```\nb\n````"
                             (cmacs-lattice-chat--input-string)))))

;; With Evil: run as cmacs-evil-tests.el says, with the packages on the
;; load path; without them these skip.

(defmacro cmacs-lattice-test--evil (&rest body)
  "Run BODY as `cmacs-lattice-test--writing' does, in normal state."
  (declare (indent 0) (debug t))
  `(progn
     (skip-unless (and (require 'evil nil t) (require 'evil-snipe nil t)))
     (cmacs-lattice-test--writing
       (evil-local-mode 1)
       (evil-snipe-local-mode 1)
       (evil-normal-state)
       (cl-flet ((keys (keys) (execute-kbd-macro (kbd keys)))
                 (input () (cmacs-lattice-chat--input-string)))
         ,@body))))

(ert-deftest cmacs-lattice-test-evil-writing ()
  "Evil's line commands work in what is written, on its first line too."
  (cmacs-lattice-test--evil
    (keys "i one RET two <escape>")
    (should (equal (input) "one\ntwo"))
    (keys "0 x")
    (should (equal (input) "one\nwo"))
    (keys "k d d")
    (should (equal (input) "wo"))
    (keys "d d")
    (should (equal (input) ""))
    (keys "p i x <escape> c c new <escape>")
    (should (string-search "new" (input)))
    (keys "u")
    (keys "C-c C-k I start <escape>")
    (should (equal (input) "start"))
    (keys "0 i > <escape> A ! <escape>")
    (should (equal (input) ">start!"))
    (keys "V d")
    (should (equal (input) ""))
    (keys "i sent <escape> Z Z")
    (cmacs-lattice-test--wait
     (lambda () (equal "sent" (alist-get 'text (cmacs-lattice-test--params
                                                "chat.text")))))))

(ert-deftest cmacs-lattice-test-evil-messages ()
  "On a message the editing keys are commands, and movement is Evil's."
  (cmacs-lattice-test--evil
    (goto-char (point-min))
    (search-forward "hell")
    (let ((at (point)))
      (keys "h l")
      (should (= (point) at)))
    (keys "k")
    (should (< (point) cmacs-lattice-chat--input))
    (keys "j r")
    (should (equal (cmacs-lattice--get 'event_id cmacs-lattice-chat--reply)
                   "$m"))
    (goto-char (point-min))
    (keys "i text <escape>")
    (should (equal (input) "text"))
    (keys "g g")
    (should (= (point) (point-min)))
    (keys "G")
    (should (>= (point) cmacs-lattice-chat--input))
    (goto-char (1- (point-max)))
    (keys "r T")
    (should (equal (input) "texT"))
    (should (eq (key-binding "s") 'evil-snipe-s))))

(ert-deftest cmacs-lattice-test-evil-rooms ()
  "The room list opens in normal state and j moves."
  (skip-unless (and (require 'evil nil t) (require 'evil-snipe nil t)))
  (cmacs-lattice-test--with nil
    (cmacs-lattice-test--event
     "rooms.changed" '((account . "@me:x")
                       (rooms . [((room_id . "!r:x") (name . "One"))
                                 ((room_id . "!s:x") (name . "Two")
                                  (unread_count . 2))])))
    (cmacs-lattice-test--wait (lambda () (cmacs-lattice-room "!s:x")))
    (cmacs-lattice-rooms)
    (evil-local-mode 1)
    (should (eq evil-state 'normal))
    (cl-flet ((keys (keys) (execute-kbd-macro (kbd keys))))
      (goto-char (point-min))
      (keys "] u")
      (should (equal (get-text-property (point) 'cmacs-lattice-room) "!s:x"))
      (keys "[ [")
      (should (get-text-property (point) 'cmacs-lattice-group))
      (let ((line (line-number-at-pos)))
        (keys "j")
        (should (= (line-number-at-pos) (1+ line))))
      (keys "RET")
      (should (derived-mode-p 'cmacs-lattice-chat-mode)))
    (kill-buffer cmacs-lattice-rooms--buffer)))

(ert-deftest cmacs-lattice-test-doom-localleader ()
  "SPC m has the commands under Doom's keys."
  (skip-unless (and (require 'evil nil t) (require 'general nil t)))
  (let ((doom-localleader-key "SPC m") (doom-localleader-alt-key "M-SPC m")
        (map (make-sparse-keymap)))
    (defvar cmacs-lattice-test--map)
    (setq cmacs-lattice-test--map map)
    (should (cmacs-evil-localleader
             'cmacs-lattice-test--map
             '(("c" "send" cmacs-lattice-chat-send) ("i" "insert" nil)
               ("if" "file" cmacs-lattice-chat-attach))))
    (let ((normal (evil-get-auxiliary-keymap map 'normal)))
      (should (eq (lookup-key normal (kbd "SPC m c"))
                  'cmacs-lattice-chat-send))
      (should (eq (lookup-key normal (kbd "SPC m i f"))
                  'cmacs-lattice-chat-attach)))))

(provide 'cmacs-lattice-tests)
;;; cmacs-lattice-tests.el ends here
