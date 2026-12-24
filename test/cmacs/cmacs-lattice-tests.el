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
     (let* ((dir (make-temp-file "cl" t))
            (cmacs-lattice-socket (expand-file-name "s" dir))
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
         (delete-directory dir t)))))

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
          (cmacs-lattice-chat-return)
          (cmacs-lattice-test--wait
           (lambda () (equal (cmacs-lattice-chat--input-string) "psst")))
          (should (string-search "Bob has 1 session" question))
          (should-not accepted)
          (setq yes t cmacs-lattice-test--asked nil)
          (goto-char (point-max))
          (cmacs-lattice-chat-return)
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

(provide 'cmacs-lattice-tests)
;;; cmacs-lattice-tests.el ends here
