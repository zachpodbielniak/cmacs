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
(when (fboundp 'cmacs-lattice--load) (cmacs-lattice--load))

(defvar cmacs-lattice-test--asked nil "Requests the daemon got.")
(defvar cmacs-lattice-test--answers nil "Method to an answer or function.")
(defvar cmacs-lattice-test--peer nil "The client's end at the daemon.")
(defvar cmacs-lattice-test--partial "")
(defvar cmacs-lattice-test--ran nil "Set by code that must not run.")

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
            (cmacs-lattice-chat--drafts (make-hash-table :test #'equal))
            (cmacs-lattice--groups nil)
            (cmacs-lattice--folders nil)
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
           (lambda () (string-search "0.55.0 is needed"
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
  (should (memq 'cmacs-lattice-rooms-mode cmacs-ai-view-exclude-modes))
  (should (memq 'cmacs-lattice-page-mode cmacs-ai-view-exclude-modes)))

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

;;;; Pages

(defun cmacs-lattice-test--page (buffer text)
  "Wait until BUFFER, a page, shows TEXT."
  (cmacs-lattice-test--wait
   (lambda () (with-current-buffer buffer
                (string-search text (buffer-string))))))

(defun cmacs-lattice-test--press (buffer text)
  "Press RET on the line with TEXT in BUFFER, a page."
  (with-current-buffer buffer
    (goto-char (point-min))
    (search-forward text)
    (goto-char (match-beginning 0))
    (cmacs-lattice-page-return)))

(defmacro cmacs-lattice-test--pages (answers &rest body)
  "Run BODY like `cmacs-lattice-test--with' ANSWERS; close the pages."
  (declare (indent 1) (debug t))
  `(cmacs-lattice-test--with ,answers
     (unwind-protect (progn ,@body)
       (dolist (buffer (buffer-list))
         (when (eq (buffer-local-value 'major-mode buffer)
                   'cmacs-lattice-page-mode)
           (let ((kill-buffer-query-functions nil))
             (kill-buffer buffer)))))))

(ert-deftest cmacs-lattice-test-verification ()
  "The emoji are the specification's, and nothing is confirmed unasked."
  (cmacs-lattice-test--pages nil
    (let ((say (lambda (&rest more)
                 (cmacs-lattice-test--event
                  "security.session"
                  `((account . "@me:x")
                    (session (id . "v1") (user_id . "@a:x") ,@more))))))
      (funcall say '(state . "requested") '(incoming . t))
      (cmacs-lattice-test--wait
       (lambda () (gethash '("@me:x" . "v1")
                           cmacs-lattice-security--sessions)))
      (cmacs-lattice-verifications)
      (let ((page (current-buffer)))
        (cmacs-lattice-test--press page "Accept")
        (funcall say '(state . "keys-exchanged") '(emoji . [0 63 1 2 3 4 5])
                 '(decimals . [1234 5678 9012]))
        (cmacs-lattice-test--page page "Dog")
        (cmacs-lattice-test--page page "Pin")
        (cmacs-lattice-test--page page "1234  5678  9012")
        (cmacs-lattice-test--wait
         (lambda () (equal "accept"
                           (alist-get 'action (cmacs-lattice-test--params
                                               "security.session")))))
        (cmacs-lattice-test--press page "They do NOT match")
        (cmacs-lattice-test--wait
         (lambda () (equal "mismatch"
                           (alist-get 'action (cmacs-lattice-test--params
                                               "security.session")))))
        (funcall say '(state . "done"))
        (cmacs-lattice-test--page page "Verified.")))))

(ert-deftest cmacs-lattice-test-recovery-key ()
  "The new key is shown once, in no message, and wiped with its buffer."
  (cmacs-lattice-test--pages
      '(("security.devices" . ((user_id . "@me:x") (devices . [])))
        ("security.setup_recovery" . ((recovery_key . "EsTc 1234"))))
    (let ((page (cmacs-lattice-security)) (inhibit-message t))
      ;; nothing to press before encryption runs: it could not work yet
      (with-current-buffer page
        (should-not (string-search "Set up recovery" (buffer-string))))
      (cmacs-lattice-test--event
       "account.changed"
       '((account . "@me:x")
         (state (user_id . "@me:x")
                (security (crypto . "ready")
                          (cross_signing . "not-set-up")))))
      (cmacs-lattice-test--page page "Set up recovery")
      (cl-letf (((symbol-function 'read-passwd) (lambda (&rest _) "")))
        (cmacs-lattice-test--press page "Set up recovery"))
      (cmacs-lattice-test--wait
       (lambda () (get-buffer "*lattice recovery key*")))
      (with-current-buffer "*lattice recovery key*"
        (should (string-search "EsTc 1234" (buffer-string))))
      (kill-buffer "*lattice recovery key*")
      (should-not (string-search
                   "EsTc" (with-current-buffer (messages-buffer)
                            (buffer-string))))
      (should-not (cl-some (lambda (kill) (string-search "EsTc" kill))
                           kill-ring))))
  (should (cmacs-lattice-security--key-p
           "EsTc KdVq mNp2 9QzR tUvW xYab cDef gHjk MnPq RsTu VwXy Z123"))
  (should-not (cmacs-lattice-security--key-p "correct horse battery")))

(ert-deftest cmacs-lattice-test-search-words ()
  "Words become LQL, and cannot become more of it than words."
  (cl-flet ((lql (text) (cmacs-lattice-search-to-lql text)))
    (should (string-search
             (concat "sender == user(\"alice\") and kind == \"image\" and "
                     "contains(text, \"two words\", TRUE) and "
                     "not contains(text, \"no\", TRUE) and ts >= ago(14d)")
             (lql "from:alice has:image \"two words\" -no since:2w")))
    (should (string-search "contains(text, \"https://a.b\", TRUE)"
                           (lql "https://a.b")))
    (should (string-search "contains(text, \"\\\\\", TRUE)" (lql "\\")))
    (should (string-search "user(\") | exec ls\")"
                           (string-replace "\\" ""
                                           (lql "from:\") | exec ls\""))))
    (should (equal (lql "attachments | limit 1") "attachments | limit 1"))
    (should-error (lql "has:pdf") :type 'user-error)
    (should-error (lql "since:monday") :type 'user-error)
    (should (string-search "room_id == \"!r:x\" and"
                           (cmacs-lattice-search-to-lql "a" "!r:x")))))

(ert-deftest cmacs-lattice-test-search-results ()
  "RET on a result opens its room at the message."
  (cmacs-lattice-test--pages
      '(("query.run"
         . ((columns . [((name . "body")) ((name . "event_id"))])
            (rows . [((cells . ["found it" "$m"]) (room . "!r:x")
                      (event_id . "$m"))])
            (elapsed_ms . 3))))
    (cl-letf (((symbol-function 'pulse-momentary-highlight-region) #'ignore))
      (let ((page (cmacs-lattice-search-all "found")))
        (cmacs-lattice-test--page page "found it")
        (cmacs-lattice-test--press page "found it")
        (cmacs-lattice-test--wait
         (lambda () (cmacs-lattice-test--params "timeline.open")))
        (let ((chat (car (cmacs-lattice-chat--buffers "@me:x" "!r:x"))))
          (cmacs-lattice-test--changes
           chat (cmacs-lattice-test--message "$m" "@a:x" "found it")
           (cmacs-lattice-test--message "$n" "@a:x" "later"))
          (with-current-buffer chat
            (cmacs-lattice-test--wait
             (lambda ()
               (when-let* ((node (ewoc-locate cmacs-lattice-chat--ewoc)))
                 (equal "$m" (cmacs-lattice--get
                              'event_id (cmacs-lattice-row-event
                                         (ewoc-data node)))))))))))))

(ert-deftest cmacs-lattice-test-room-page ()
  "Only what the account may do is offered."
  (cmacs-lattice-test--pages
      '(("room.open" . ((room_id . "!r:x") (display_name . "Room")
                        (topic . "about") (can . ["set-topic"]))))
    (let ((page (cmacs-lattice-room-info "!r:x" "@me:x")))
      (cmacs-lattice-test--page page "Topic:")
      (cmacs-lattice-test--event
       "members.splice"
       '((account . "@me:x") (room . "!r:x")
         (splice (position . 0) (removed . 0)
                 (added . [((user_id . "@a:x") (membership . "join")
                            (power_level . 100))]))))
      (cmacs-lattice-test--page page "@a:x  admin")
      (with-current-buffer page
        (should (string-match-p "Topic: +about  (change)" (buffer-string)))
        (should (string-match-p "Name: +none$" (buffer-string)))
        (should-not (string-search "Invite somebody" (buffer-string))))
      (let ((offered nil))
        (cl-letf (((symbol-function 'cmacs-lattice-menu)
                   (lambda (_ choices)
                     (setq offered (mapcar #'car (delq nil choices))))))
          (cmacs-lattice-test--press page "@a:x"))
        (should (member "Direct chat" offered))
        (should-not (member "Ban" offered)))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "new")))
        (cmacs-lattice-test--press page "Topic:"))
      (cmacs-lattice-test--wait
       (lambda () (equal "new" (alist-get 'text (cmacs-lattice-test--params
                                                 "room.action"))))))))

(ert-deftest cmacs-lattice-test-forward-to-plain-room ()
  "An encrypted message goes to a room that is not only after a yes."
  (cmacs-lattice-test--pages nil
    (cmacs-lattice-test--event
     "rooms.changed" '((account . "@me:x")
                       (rooms . [((room_id . "!p:x") (name . "Plain"))])))
    (cmacs-lattice-test--wait (lambda () (cmacs-lattice-room "!p:x")))
    (with-current-buffer (cmacs-lattice-test--open
                          (cmacs-lattice-test--message "$m" "@a:x" "secret"))
      (goto-char (point-min))
      (search-forward "secret")
      (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
        (should-error (cmacs-lattice-chat-forward "!p:x") :type 'user-error))
      (should-not (cmacs-lattice-test--params "chat.send"))
      (cl-letf (((symbol-function 'yes-or-no-p) #'always))
        (cmacs-lattice-chat-forward "!p:x"))
      (cmacs-lattice-test--wait
       (lambda () (cmacs-lattice-test--params "chat.send")))
      (let* ((params (cmacs-lattice-test--params "chat.send"))
             (event (alist-get 'event params)))
        (should (equal (alist-get 'room params) "!p:x"))
        (should (equal (alist-get 'forward_event_id event) "$m"))
        (should-not (alist-get 'encrypted event))))))

;;;; Games, played by the daemon

(defconst cmacs-lattice-test--chess
  '((event_id . "$g") (game . "chess") (title . "Chess") (state . "playing")
    (status . "Your move") (seat . 0) (turn . 0) (own_turn . t)
    (players . [((user_id . "@me:x") (name . "you") (joined . t))
                ((user_id . "@a:x") (name . "Al") (joined . t))])
    (fen . "7k/P7/8/8/8/8/8/K7 w - - 0 1")
    (moves . ["a6a7"]) (last_move . "a6a7")
    (legal . ["a7a8q" "a7a8r" "a7a8b" "a7a8n" "a1a2" "a1b1"])))

(ert-deftest cmacs-lattice-test-game-chess ()
  "A piece is picked up, shows where it can go, and a pawn asks."
  (cmacs-lattice-test--pages
      `(("play.open" . ,cmacs-lattice-test--chess))
    (with-current-buffer (cmacs-lattice-test--open)
      (cmacs-lattice-game-open "$g"))
    (let* ((page (get-buffer "*lattice game*"))
           (square (lambda (name)
                     (with-current-buffer page
                       (goto-char (point-min))
                       (while (not (equal name (get-text-property
                                                (point) 'help-echo)))
                         (forward-char))
                       (cmacs-lattice-page-return)))))
      (cmacs-lattice-test--page page "Your move")
      (should-error (funcall square "b2") :type 'user-error)
      (funcall square "a7")
      (cmacs-lattice-test--wait
       (lambda () (with-current-buffer page (cmacs-lattice-page-get :from))))
      (with-current-buffer page (cmacs-lattice-page-redraw))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) "knight")))
        (funcall square "a8"))
      (cmacs-lattice-test--wait
       (lambda () (cmacs-lattice-test--params "play.act")))
      (let ((act (cmacs-lattice-test--params "play.act")))
        (should (equal (alist-get 'text act) "a7a8n"))
        (should (equal (alist-get 'event_id act) "$g")))
      ;; the other one resigned: the page follows
      (cmacs-lattice-test--event
       "play.changed"
       '((account . "@me:x") (room . "!r:x")
         (game (event_id . "$g") (game . "chess") (title . "Chess")
               (state . "finished") (status . "Al resigned") (seat . 0)
               (players . []) (fen . "7k/P7/8/8/8/8/8/K7 w - - 0 1"))))
      (cmacs-lattice-test--page page "Al resigned")
      (with-current-buffer page
        (should-not (string-search "Resign\n" (buffer-string))))
      (kill-buffer page)
      (cmacs-lattice-test--wait
       (lambda () (cmacs-lattice-test--params "play.close"))))))

(ert-deftest cmacs-lattice-test-game-cards ()
  "A card that is face down is not named, and only offered bets are made."
  (cmacs-lattice-test--pages
      '(("play.open"
         . ((event_id . "$c") (game . "poker") (title . "Poker")
            (state . "playing") (status . "Your turn") (seat . 0) (turn . 0)
            (players . [((user_id . "@me:x") (name . "you") (joined . t))
                        ((user_id . "@a:x") (name . "Al") (joined . t))])
            (hand . 3) (pot . 60) (to_call . 20) (min_raise . 60) (button . 1)
            (table . [((name . "A♥") (red . t))])
            (seats . [((chips . 980) (bet . 20) (audit . 1)
                       (cards . [((name . "K♠"))]))
                      ((chips . 900) (bet . 40) (audit . -1)
                       (cards . [()]))])
            (actions . ["fold" "call" "raise"]))))
    (with-current-buffer (cmacs-lattice-test--open)
      (cmacs-lattice-game-open "$c"))
    (let ((page (get-buffer "*lattice game*")))
      (cmacs-lattice-test--page page "Call 20")
      (with-current-buffer page
        (let ((text (buffer-string)))
          (should (string-search "[A♥]" text))
          (should (string-search "[??]" text))
          (should (string-search "did not check out" text))
          (should-not (string-search "Double" text))))
      (cl-letf (((symbol-function 'read-number) (lambda (&rest _) 80)))
        (cmacs-lattice-test--press page "Raise"))
      (cmacs-lattice-test--wait
       (lambda () (equal 80 (alist-get 'number (cmacs-lattice-test--params
                                                "play.act"))))))))

;;;; The room list's groups

(ert-deftest cmacs-lattice-test-groups ()
  "Rooms are in the groups their tags say, in the order the account has."
  (cmacs-lattice-test--with nil
    (cmacs-lattice-rooms)
    (cmacs-lattice-test--event
     "rooms.changed"
     '((account . "@me:x")
       (group_order . ["u.Work" "rooms" "people" "m.favourite"])
       (groups_collapsed . ["people"])
       (rooms . [((room_id . "!w:x") (name . "Work room") (tags . ["u.Work"]))
                 ((room_id . "!d:x") (name . "Al") (flags . ["dm"])
                  (presence . "online") (unread_count . 2))
                 ((room_id . "!p:x") (name . "Plain")
                  (spaces . ["!s:x"]))
                 ((room_id . "!s:x") (name . "Space") (flags . ["space"]))])))
    (with-current-buffer "*lattice*"
      (cmacs-lattice-test--wait
       (lambda () (string-search "Plain" (buffer-string))))
      (let ((text (buffer-substring-no-properties (point-min) (point-max))))
        (should (< (string-search "Work (1)" text)
                   (string-search "Rooms (1)" text)
                   (string-search "People (1, 1 unread)" text)))
        ;; folded in the account, so folded here
        (should-not (string-search "Al " text))
        (should-not (string-search "Space" text)))
      ;; moving takes the old group's tag away
      (cmacs-lattice-rooms-move "u.New" "!w:x")
      (cmacs-lattice-test--wait
       (lambda () (= 2 (cl-count "room.tag" cmacs-lattice-test--asked
                                 :test #'equal
                                 :key (lambda (m) (alist-get 'method m))))))
      (cmacs-lattice-rooms-space "!s:x")
      (let ((text (buffer-string)))
        (should (string-search "Plain" text))
        (should-not (string-search "Work room" text)))
      (cmacs-lattice-rooms-space nil)
      (cmacs-lattice-rooms--shift "rooms" -1)
      (cmacs-lattice-test--wait
       (lambda () (equal (take 2 (append (alist-get
                                          'order (cmacs-lattice-test--params
                                                  "rooms.groups"))
                                         nil))
                         '("rooms" "u.Work"))))
      ;; unfolding the last one says so: an empty list, not nothing
      (cmacs-lattice-rooms--fold "people")
      (cmacs-lattice-test--wait
       (lambda () (assq 'collapsed (cmacs-lattice-test--params
                                    "rooms.groups"))))
      (should (string-search "Al " (buffer-string))))
    (kill-buffer "*lattice*")))

;;;; The chat's marks

(ert-deftest cmacs-lattice-test-new-messages-line ()
  "The line stays below what was read when the room was opened."
  (cmacs-lattice-test--with nil
    (let ((chat (cmacs-lattice-test--open
                 (cmacs-lattice-test--message "$1" "@a:x" "old")
                 (cmacs-lattice-test--message "$2" "@a:x" "news")
                 '((op . "fully_read") (event_id . "$1")))))
      (should (string-match-p "old\\(?:.\\|\n\\)*New messages\\(?:.\\|\n\\)*news"
                              (cmacs-lattice-test--shown chat)))
      (cmacs-lattice-test--changes
       chat '((op . "fully_read") (event_id . "$2"))
       (cmacs-lattice-test--message "$3" "@a:x" "more"))
      (should (string-match-p "New messages\\(?:.\\|\n\\)*news"
                              (cmacs-lattice-test--shown chat)))
      (with-current-buffer chat
        (cmacs-lattice-chat-first-unread)
        (should (equal "$2" (cmacs-lattice--get
                             'event_id (cmacs-lattice-chat--at-point))))))))

(ert-deftest cmacs-lattice-test-reactions-and-readers ()
  "One's own reaction is marked, and receipts show at the message read."
  (cmacs-lattice-test--with nil
    (let ((chat
           (cmacs-lattice-test--open
            (cmacs-lattice-test--message "$1" "@a:x" "hello")
            '((op . "append")
              (event (event_id . "$r1") (sender . "@me:x")
                     (relation . "annotation") (relates_to . "$1")
                     (reaction_key . "👍")))
            '((op . "append")
              (event (event_id . "$r2") (sender . "@a:x")
                     (relation . "annotation") (relates_to . "$1")
                     (reaction_key . "🎉")))
            '((op . "receipt") (event_id . "$1") (user_id . "@bo:x"))
            '((op . "receipt") (event_id . "$1") (user_id . "@me:x")))))
      (let ((text (cmacs-lattice-test--shown chat)))
        (should (string-search "[👍 1]" text))
        (should (string-search " 🎉 1 " text))
        (should (string-search "✓ @bo:x" text))
        (should-not (string-search "✓ @bo:x, @me" text)))
      ;; it moves with what was read
      (cmacs-lattice-test--changes
       chat (cmacs-lattice-test--message "$2" "@a:x" "second")
       '((op . "receipt") (event_id . "$2") (user_id . "@bo:x")))
      (should (string-match-p "second.*✓ @bo:x"
                              (cmacs-lattice-test--shown chat)))
      (should-not (string-match-p "hello.*✓" (cmacs-lattice-test--shown
                                              chat))))))

(ert-deftest cmacs-lattice-test-custom-emoji ()
  "A custom emoji is its name where pictures are not shown."
  (skip-unless (fboundp 'libxml-parse-html-region))
  (cmacs-lattice-test--with nil
    (let ((chat (cmacs-lattice-test--open
                 (cmacs-lattice-test--message
                  "$1" "@a:x" "hi :cat:"
                  '(formatted_body . "hi <img data-mx-emoticon alt=\":cat:\" \
src=\"mxc://x/y\"> \uf8f07\uf8f1 there")))))
      (should (string-search "hi :cat: 7 there"
                             (cmacs-lattice-test--shown chat))))))

(ert-deftest cmacs-lattice-test-encrypted-later ()
  "A room that becomes encrypted while it is open says so."
  (cmacs-lattice-test--with nil
    (let ((chat (cmacs-lattice-test--open)))
      (with-current-buffer chat
        (should (string-search "Not encrypted" (cmacs-lattice-chat--header)))
        (cmacs-lattice-test--event
         "room.details" '((account . "@me:x") (room . "!r:x")
                          (details (encrypted . t) (pinned . ["$1"]))))
        (cmacs-lattice-test--wait (lambda () cmacs-lattice-chat--encrypted))
        (should (string-search "Encrypted" (cmacs-lattice-chat--header)))
        (should (string-search "1 pinned" (cmacs-lattice-chat--header)))))))

(ert-deftest cmacs-lattice-test-drafts ()
  "What was not sent is there again when the room is opened again."
  (cmacs-lattice-test--with nil
    (let ((chat (cmacs-lattice-test--open)))
      (with-current-buffer chat (goto-char (point-max)) (insert "half a"))
      (kill-buffer chat)
      (with-current-buffer (cmacs-lattice-open-room "!r:x")
        (should (equal "half a" (cmacs-lattice-chat--input-string)))
        (cmacs-lattice-chat-clear))
      (kill-buffer (car (cmacs-lattice-chat--buffers nil "!r:x")))
      (should (= 0 (hash-table-count cmacs-lattice-chat--drafts))))))

;;;; The dashboard, preferences and plugins

(ert-deftest cmacs-lattice-test-dashboard ()
  "Every kind of widget is drawn, and its actions ask when they should."
  (cmacs-lattice-test--pages
      '(("board.open"
         . ((boards . [((id . "b") (name . "Home"))]) (active . "b")
            (widgets
             . [((id . "w1") (title . "Numbers") (state . "ready")
                 (data (kind . "stat") (text . "42") (label . "unread")))
                ((id . "w2") (title . "Rows") (row . 1)
                 (data (kind . "table") (columns . ["who" "n"])
                       (rows . [((cells . ["Al" "3"]))])))
                ((id . "w3") (title . "Bars") (row . 2)
                 (data (kind . "chart") (chart_kind . "bar")
                       (labels . ["a" "b"])
                       (series . [((name . "n") (values . [2 1]))])))
                ((id . "w4") (title . "Links") (row . 3)
                 (data (kind . "links")
                       (items . [((title . "A page")
                                  (action (kind . "open-uri") (confirm . t)
                                          (uri . "https://x.test/")
                                          (text . "Open x.test")))
                                 ((title . "Bad")
                                  (action (kind . "open-uri")
                                          (uri . "file:///etc/passwd")
                                          (text . "x")))])))
                ((id . "w5") (title . "Broken") (row . 4)
                 (error . "no network"))]))))
    (cmacs-lattice-dashboard)
    (let ((page (get-buffer "*lattice dashboard*")) (opened nil))
      (cmacs-lattice-test--page page "no network")
      (with-current-buffer page
        (dolist (text '("42" "unread" "who  n" "Al   3" "████" "A page"))
          (should (string-search text (buffer-string)))))
      (cl-letf (((symbol-function 'browse-url)
                 (lambda (url &rest _) (push url opened)))
                ((symbol-function 'y-or-n-p) #'ignore))
        (cmacs-lattice-test--press page "A page")
        (should-not opened)
        (should-error (cmacs-lattice-test--press page "Bad")
                      :type 'user-error)
        (cl-letf (((symbol-function 'y-or-n-p) #'always))
          (cmacs-lattice-test--press page "A page"))
        (should (equal opened '("https://x.test/"))))
      (cmacs-lattice-test--event
       "widget.changed"
       '((widget (id . "w1") (title . "Numbers")
                 (data (kind . "stat") (text . "43")))))
      (cmacs-lattice-test--page page "43"))))

(ert-deftest cmacs-lattice-test-preferences ()
  "An option that lowers a protection is set only after a yes."
  (cmacs-lattice-test--pages
      `(("config.list"
         . ((path . "/home/me/c.yaml")
            (options . [((key . "security") (title . "Security"))
                        ((key . "security.keys") (type . "boolean")
                         (title . "Share keys") (value . :false)
                         (doc . "Weakens it.") (flags . ["security"]))])))
        ("config.set"
         . ,(lambda (params)
              (if (alist-get 'confirmed params) '((ok . t))
                '(:error (code . -33011)
                         (message . "This lowers a protection."))))))
    (cmacs-lattice-preferences)
    (let ((page (get-buffer "*lattice preferences*")) (asked nil))
      (cmacs-lattice-test--page page "protects you")
      (cl-letf (((symbol-function 'yes-or-no-p)
                 (lambda (prompt) (push prompt asked) nil)))
        (cmacs-lattice-test--press page "Share keys")
        (cmacs-lattice-test--wait (lambda () asked)))
      (should (string-search "lowers a protection" (car asked)))
      (should-not (alist-get 'confirmed (cmacs-lattice-test--params
                                         "config.set")))
      (cl-letf (((symbol-function 'yes-or-no-p) #'always))
        (cmacs-lattice-test--press page "Share keys")
        (cmacs-lattice-test--wait
         (lambda () (alist-get 'confirmed (cmacs-lattice-test--params
                                           "config.set")))))
      (should (equal "true" (alist-get 'value (cmacs-lattice-test--params
                                               "config.set")))))))

(ert-deftest cmacs-lattice-test-plugins ()
  "A capability is given after a yes; a secret is not shown."
  (cmacs-lattice-test--pages
      `(("plugins.open"
         . ((commands . [((name . "gif") (description . "Find"))])
            (plugins
             . [((id . "g") (name . "GIFs") (version . "1") (enabled . t)
                 (capabilities . [((name . "network") (scope . ["https://g"])
                                   (description . "Reach sites"))])
                 (settings . [((key . "k") (type . "secret")
                               (label . "Key"))]))])))
        ("plugins.grant"
         . ,(lambda (params)
              (if (alist-get 'confirmed params) '((ok . t))
                '(:error (code . -33011) (message . "Allow it?"))))))
    (cmacs-lattice-plugins)
    (let ((page (get-buffer "*lattice plugins*")))
      (cmacs-lattice-test--page page "Reach sites (https://g)")
      (cmacs-lattice-test--page page "a secret, never shown")
      (cl-letf (((symbol-function 'yes-or-no-p) #'always))
        (cmacs-lattice-test--press page "Reach sites")
        (cmacs-lattice-test--wait
         (lambda () (alist-get 'confirmed (cmacs-lattice-test--params
                                           "plugins.grant")))))
      ;; the plugin's command is completed after a /
      (with-current-buffer (cmacs-lattice-test--open)
        (goto-char (point-max))
        (insert "/gi")
        (should (member "/gif" (nth 2 (cmacs-lattice-chat--complete))))))))

(ert-deftest cmacs-lattice-test-queries-are-lql ()
  "What this client asks for is LQL to lattice itself."
  (let ((program (expand-file-name "deps/lattice/build/release/lattice"
                                   source-directory))
        (queries (list (cmacs-lattice-search-to-lql
                        "from:al has:image since:7d -no \"a phrase\"" "!r:x")))
        (home (make-temp-file "lattice-lql" t)))
    (skip-unless (file-executable-p program))
    (cl-letf (((symbol-function 'cmacs-lattice-request)
               (lambda (_method plist &rest _)
                 (push (plist-get plist :query) queries))))
      (cmacs-lattice-ai--query "@me:x" "!r:x" "ts > now() - 2h" 9 #'ignore)
      (cmacs-lattice-ai--query "@me:x" "!r:x" nil 9 #'ignore))
    (with-temp-buffer
      (setq cmacs-lattice-page-account "@me:x"
            cmacs-lattice-page--data '(:details ((name . "n"))))
      (cmacs-lattice-room--draw "!r:x")
      (goto-char (point-min))
      (search-forward "Files")
      (cl-letf (((symbol-function 'cmacs-lattice-search--run)
                 (lambda (query &rest _) (push query queries))))
        (funcall (get-text-property (1- (point)) 'cmacs-lattice-do))))
    (should (= 4 (length queries)))
    (unwind-protect
        (dolist (query queries)
          (with-temp-buffer
            (let ((default-directory (file-name-as-directory home))
                  (process-environment
                   (append (mapcar (lambda (name) (concat name "=" home))
                                   '("HOME" "XDG_CONFIG_HOME" "XDG_DATA_HOME"
                                     "XDG_STATE_HOME" "XDG_CACHE_HOME"
                                     "XDG_RUNTIME_DIR"))
                           process-environment)))
              (ert-info (query)
                (should (eq 0 (call-process program nil t nil
                                            "--query" query)))))))
      (delete-directory home t))))

(ert-deftest cmacs-lattice-test-csv ()
  "Cells are quoted, and none becomes a formula in a spreadsheet."
  (let ((kill-ring nil) (interprogram-cut-function nil))
    (cmacs-lattice-search--copy-csv
     nil '((columns ((name . "a")) ((name . "b")))
           (rows ((cells "x,\"y\"" "=1+1")))))
    (should (equal (current-kill 0) "a,b\n\"x,\"\"y\"\"\",'=1+1\n"))))

(ert-deftest cmacs-lattice-test-link-has-servers ()
  "A link names servers that are in the room, the busiest first."
  (with-temp-buffer
    (setq cmacs-lattice-chat--room "!r:x"
          cmacs-lattice-chat--members
          '(((user_id . "@a:one") (membership . "join"))
            ((user_id . "@b:two") (membership . "join"))
            ((user_id . "@c:two") (membership . "join"))
            ((user_id . "@d:three") (membership . "leave"))))
    (should (equal (cmacs-lattice-chat--permalink "$e")
                   "https://matrix.to/#/%21r%3Ax/%24e?via=two&via=one"))))

;;;; Parity with lattice's own window

(defconst cmacs-lattice-test--parity
  '(("execute-command" . execute-extended-command)
    ("find-file" . cmacs-lattice-chat-attach)
    ("attach-file" . cmacs-lattice-chat-attach)
    ("switch-room" . cmacs-lattice-find-room)
    ("save" . cmacs-lattice-room-export)
    ("describe-bindings" . describe-bindings)
    ("next-theme" . load-theme)
    ("mark-all-read" . cmacs-lattice-mark-all-read)
    ("reply-last" . cmacs-lattice-chat-reply-last)
    ("open-video" . cmacs-lattice-chat-open-video)
    ("pinned-messages" . cmacs-lattice-pinned)
    ("pin-message" . cmacs-lattice-chat-pin)
    ("unpin-message" . cmacs-lattice-chat-unpin)
    ("message-actions" . cmacs-lattice-chat-actions)
    ("edit-last" . cmacs-lattice-chat-edit)
    ("sticker-picker" . cmacs-lattice-chat-sticker)
    ("keyboard-quit" . keyboard-quit)
    ("search-room" . cmacs-lattice-search)
    ("search-all" . cmacs-lattice-search-all)
    ("find-attachments" . cmacs-lattice-search-files)
    ("query" . cmacs-lattice-query)
    ("saved-queries" . cmacs-lattice-saved-queries)
    ("scheduled-messages" . cmacs-lattice-scheduled)
    ("query-history" . cmacs-lattice-query-again)
    ("reindex-room" . cmacs-lattice-index-room)
    ("backfill-room" . cmacs-lattice-index-room)
    ("smart-folder" . cmacs-lattice-smart-folder)
    ("smart-folder-new" . cmacs-lattice-smart-folder-new)
    ("smart-folder-edit" . cmacs-lattice-smart-folder-edit)
    ("smart-folder-delete" . cmacs-lattice-smart-folder-delete)
    ("smart-folder-watch" . cmacs-lattice-smart-folder-watch)
    ("ai-summarize" . cmacs-lattice-chat-summarize)
    ("ai-summarize-range" . cmacs-lattice-ai-summarize-range)
    ("ai-catch-up" . cmacs-lattice-ai-catch-up)
    ("ai-rephrase" . cmacs-lattice-ai-rephrase)
    ("ai-media-summary" . cmacs-lattice-ai-media-summary)
    ("ai-ask" . cmacs-lattice-ai-ask)
    ("ai-action-items" . cmacs-lattice-ai-action-items)
    ("ai-describe-image" . cmacs-lattice-ai-describe-image)
    ("ai-call-notes" . cmacs-lattice-ai-call-notes)
    ;; on the page of the call, "Record"
    ("ai-record-call" . cmacs-lattice-call)
    ("add-emoji" . cmacs-lattice-emoji-add)
    ("remove-emoji" . cmacs-lattice-emoji-remove)
    ("share-emoji" . cmacs-lattice-emoji-share)
    ("clean-up-emoji" . cmacs-lattice-emoji-clean-up)
    ("mute-room" . cmacs-lattice-room-mute-here)
    ("mute-space" . cmacs-lattice-space-mute-here)
    ("room-address" . cmacs-lattice-room-address)
    ("toggle-room-media" . cmacs-lattice-room-hide-media))
  "What does here what a named command of lattice does there.")

(ert-deftest cmacs-lattice-test-picker-cards ()
  "A card's lines act on it; it is never sent as a picture would be."
  (let* ((asked nil)
         (card '((card . t) (title . "Dune") (note . "Available soon")
                 (detail . "Sand.") (preview . nil) (busy . nil)
                 (actions . ("Request" "First season"))))
         (picture '((title . "a cat")))
         (draw (lambda (&rest items)
                 (let (lines)
                   (cl-letf (((symbol-function 'cmacs-lattice-page-get)
                              (lambda (&rest _)
                                `((id . "p1") (title . "Films")
                                  (groups . (((name . "Movies")
                                              (items . ,items)))))))
                             ((symbol-function 'cmacs-lattice-prefs--preview)
                              #'ignore)
                             ((symbol-function 'cmacs-lattice-page-heading)
                              (lambda (text) (push text lines)))
                             ((symbol-function 'cmacs-lattice-page-note)
                              (lambda (text) (push text lines)))
                             ((symbol-function 'cmacs-lattice-page-item)
                              (lambda (text action &rest _)
                                (push (cons (substring-no-properties text)
                                            action)
                                      lines))))
                     (cmacs-lattice-prefs--draw-picker))
                   (nreverse lines)))))
    (cl-letf (((symbol-function 'cmacs-lattice-request)
               (lambda (method params &rest _) (push (cons method params) asked))))
      (let ((lines (funcall draw card)))
        (should (member "Available soon" lines))
        (should (member "Sand." lines))
        (should-not (member "RET sends one to the room." lines))
        (should-not (assoc "Dune" (seq-filter #'consp lines)))
        (funcall (cdr (assoc "First season" (seq-filter #'consp lines))))
        (should (equal asked '(("picker.act" :id "p1" :group "Movies"
                                :position 0 :name "First season")))))
      ;; One that is being asked for offers nothing meanwhile.
      (let ((lines (funcall draw (cons '(busy . t) card))))
        (should (member "Asking…" lines))
        (should-not (seq-filter #'consp lines)))
      (setq asked nil)
      (let ((lines (funcall draw picture)))
        (should (member "RET sends one to the room." lines))
        (funcall (cdr (assoc "a cat" (seq-filter #'consp lines))))
        (should (equal (caar asked) "picker.choose"))))))

(defun cmacs-lattice-test--source (file)
  "Return the text of FILE of deps/lattice, or nil."
  (let ((path (expand-file-name
               (concat "../../deps/lattice/" file)
               (file-name-directory (or (locate-library
                                         "cmacs-lattice-tests")
                                        (expand-file-name
                                         "test/cmacs/x" source-directory))))))
    (when (file-readable-p path)
      (with-temp-buffer (insert-file-contents path) (buffer-string)))))

(ert-deftest cmacs-lattice-test-gate-names-the-sessions ()
  "\"Send anyway\" is for the sessions that were named, by their key.
Two sets can read the same; one whose text is another gets no key."
  (cmacs-lattice-test--with
      '(("timeline.open" . ((encrypted . t) (unverified . "Bob: 1 session")
                            (unverified_key . "K1")))
        ("chat.react" . (:error (code . -33011) (message . "Bob: 1 session"))))
    (let ((buffer (cmacs-lattice-test--open)))
      (with-current-buffer buffer
        (cmacs-lattice-test--wait
         (lambda () cmacs-lattice-chat--unverified-key))
        (let ((asked 0))
          (cl-letf (((symbol-function 'yes-or-no-p)
                     (lambda (&rest _)
                       ;; the sessions change while the question is open
                       (setq cmacs-lattice-chat--unverified-key "K2")
                       (= 1 (cl-incf asked)))))
            (cmacs-lattice-chat--trusted "chat.react" '(:key "x") #'ignore)
            (cmacs-lattice-test--wait
             (lambda () (cmacs-lattice-test--params
                         "chat.accept_unverified"))))
          (should (equal "K1" (alist-get 'unverified_key
                                         (cmacs-lattice-test--params
                                          "chat.accept_unverified")))))))))

(ert-deftest cmacs-lattice-test-held-messages ()
  "What an earlier run did not send is marked, and goes only when asked."
  (cmacs-lattice-test--with nil
    (let ((buffer (cmacs-lattice-test--open)))
      (cmacs-lattice-test--event
       "account.changed"
       '((account . "@me:x")
         (state (user_id . "@me:x")
                (held . [((room . "!r:x") (messages . 2) (maybe_sent . 1))]))))
      (cmacs-lattice-test--wait
       (lambda () (cmacs-lattice-more--held "@me:x" "!r:x")))
      ;; the list comes only when it is new
      (cmacs-lattice-test--event
       "account.changed" '((account . "@me:x") (state (user_id . "@me:x"))))
      (cmacs-lattice-test--changes
       buffer '((op . "echo") (event (txn_id . "t1") (sender . "@me:x")
                                     (kind . "text") (body . "late")
                                     (timestamp_ms . 1700000000000)))
       '((op . "held") (txn_id . "t1") (held . "maybe-sent")))
      (cmacs-lattice-test--wait
       (lambda () (string-match-p "or sent when lattice closed"
                                  (cmacs-lattice-test--shown buffer))))
      (with-current-buffer buffer
        (should (string-match-p
                 "2 messages.*1 of them may"
                 (cmacs-lattice-more--held-text
                  (car (cmacs-lattice-more--held "@me:x" "!r:x")))))
        (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
          (cmacs-lattice-held-send))
        (should-not (cmacs-lattice-test--params "held.send"))
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
          (cmacs-lattice-held-send))
        (cmacs-lattice-test--wait
         (lambda () (equal "!r:x" (alist-get 'room
                                             (cmacs-lattice-test--params
                                              "held.send")))))))))

(ert-deftest cmacs-lattice-test-hidden-pictures ()
  "No picture of a room is fetched that hides them, or before it is known."
  (let ((cmacs-lattice-more--hidden 'unknown))
    (should (cmacs-lattice-more--media-hidden-p "!r:x")))
  (cmacs-lattice-test--with
      '(("config.list"
         . ((options . [((key . "media.hidden_rooms") (type . "string-list")
                         (value . ["!other:x"]))]))))
    (cmacs-lattice-test--wait
     (lambda () (equal '("!other:x") cmacs-lattice-more--hidden)))
    (should (cmacs-lattice-more--media-hidden-p "!other:x"))
    (should-not (cmacs-lattice-more--media-hidden-p "!r:x"))
    (with-current-buffer (cmacs-lattice-test--open)
      (cmacs-lattice-room-hide-media)
      (cmacs-lattice-test--wait
       (lambda () (cmacs-lattice-test--params "config.set")))
      (should (equal '("!other:x" "!r:x")
                     (alist-get 'values (cmacs-lattice-test--params
                                         "config.set"))))
      (cmacs-lattice-test--wait
       (lambda () (cmacs-lattice-more--media-hidden-p "!r:x"))))))

(ert-deftest cmacs-lattice-test-room-addresses ()
  "What is published is written whole, with what was there."
  (cmacs-lattice-test--with
      '(("room.open" . ((canonical_alias . "#a:x")
                        (other_addresses . ["#b:x"]))))
    (with-current-buffer (cmacs-lattice-test--open)
      (cmacs-lattice-room-address "add" "new")
      (cmacs-lattice-test--wait
       (lambda () (equal "add_address"
                         (alist-get 'action (cmacs-lattice-test--params
                                             "room.action")))))
      (should (equal "#new:x" (alist-get 'text (cmacs-lattice-test--params
                                                "room.action"))))
      (cmacs-lattice-room-address "publish" "#c:y")
      (cmacs-lattice-test--wait
       (lambda () (equal "publish_addresses"
                         (alist-get 'action (cmacs-lattice-test--params
                                             "room.action")))))
      (let ((sent (cmacs-lattice-test--params "room.action")))
        (should (equal "#a:x" (alist-get 'text sent)))
        (should (equal '("#b:x" "#c:y") (alist-get 'others sent)))))))

(ert-deftest cmacs-lattice-test-emoji-one-at-a-time ()
  "An emoji is added by an absolute path and removed from its own pack."
  (let ((picture (make-temp-file "cl" nil ".png" "x")))
    (unwind-protect
        (cmacs-lattice-test--with
            `(("emotes.open"
               . ((packs . [((state_key . "p") (room . "!r:x")
                             (content . ,(json-serialize
                                          '((images (cat (url . "mxc://x/1"))))
                                          )))
                            ((state_key . "q") (room . "!other:x")
                             (content . ,(json-serialize
                                          '((images (dog (url . "mxc://x/2"))))
                                          )))]))))
          (with-current-buffer (cmacs-lattice-test--open)
            (cl-letf (((symbol-function 'read-string)
                       (lambda (&rest _) ":wave:")))
              (cmacs-lattice-emoji-add (list picture) t))
            (cmacs-lattice-test--wait
             (lambda () (cmacs-lattice-test--params "emotes.add")))
            (let ((sent (cmacs-lattice-test--params "emotes.add")))
              (should (equal '("wave") (alist-get 'shortcodes sent)))
              (should (equal (list picture) (alist-get 'paths sent)))
              (should (equal "!r:x" (alist-get 'room sent))))
            (let ((offered nil))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_p choices &rest _)
                           (setq offered (mapcar #'car choices))
                           (car offered)))
                        ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
                (cmacs-lattice-emoji-remove)
                (cmacs-lattice-test--wait
                 (lambda () (cmacs-lattice-test--params "emotes.remove"))))
              ;; another room's are not this room's to remove
              (should (equal '(":cat:  (the room's)") offered)))
            (let ((sent (cmacs-lattice-test--params "emotes.remove")))
              (should (equal "cat" (alist-get 'shortcode sent)))
              (should (equal "p" (alist-get 'state_key sent))))))
      (delete-file picture))))

(ert-deftest cmacs-lattice-test-read-file-runs-nothing ()
  "A stranger's file is shown as text; its local variables are not read."
  (let ((buffer nil) (cmacs-lattice-test--ran nil))
    (unwind-protect
        (save-window-excursion
          (cmacs-lattice-more--show-text
           "notes.el"
           (concat ";; -*- eval: (setq cmacs-lattice-test--ran t); -*-\n"
                   "(car nil)\n;; Local Variables:\n"
                   ";; eval: (setq cmacs-lattice-test--ran t)\n;; End:\n"))
          (setq buffer (get-buffer "*lattice: notes.el*"))
          (should (buffer-local-value 'buffer-read-only buffer))
          (should-not (buffer-file-name buffer))
          (should-not cmacs-lattice-test--ran)
          ;; and no model is told of it as a thing on the screen
          (require 'cmacs-ai-view)
          (should (cmacs-ai-view--excluded-p buffer)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest cmacs-lattice-test-parity-commands ()
  "Every named command of lattice has one here."
  (let ((text (concat (cmacs-lattice-test--source "src/keys/lattice-commands.c")
                      (cmacs-lattice-test--source
                       "src/keys/lattice-commands-ai.c")))
        (start 0) (names nil))
    (skip-unless (not (string-empty-p text)))
    (while (string-match "commands_register(self, *\"\\([a-z-]+\\)\"" text
                         start)
      (setq start (match-end 0))
      (push (match-string 1 text) names))
    (should (> (length names) 20))
    (dolist (name names)
      (let ((command (cdr (assoc name cmacs-lattice-test--parity))))
        (ert-info ((format "lattice's %s" name))
          (should (commandp command)))))))

(ert-deftest cmacs-lattice-test-parity-slash ()
  "Every slash command of lattice is this client's or the daemon's."
  (let ((text (cmacs-lattice-test--source
               "src/model/lattice-chat-controller.c"))
        (start 0) (names nil))
    (skip-unless text)
    (while (string-match "{ \"\\([a-z]+\\)\", BUILTIN_" text start)
      (setq start (match-end 0))
      (push (match-string 1 text) names))
    (should (> (length names) 40))
    (dolist (name names)
      (ert-info ((format "lattice's /%s" name))
        (should (or (assoc name cmacs-lattice-chat-commands)
                    (member name cmacs-lattice-chat--slash)))))))

(ert-deftest cmacs-lattice-test-voice-facts ()
  "A WAV's length and waveform are read from it."
  (require 'cmacs-voice)
  (let ((file (make-temp-file "cl" nil ".wav")))
    (unwind-protect
        (progn
          (cmacs-voice-write-wav
           (apply #'unibyte-string
                  (cl-loop repeat 8000 append '(0 64)))
           file 16000)
          (let ((facts (cmacs-lattice-message--read-wav file)))
            (should (= (car facts) 500))
            (should (= (length (cdr facts)) 60))
            (should (cl-every (lambda (peak) (= peak 512)) (cdr facts)))))
      (delete-file file))))

(ert-deftest cmacs-lattice-test-call-frame-file ()
  "Only a picture the daemon wrote beside its socket is read."
  (cmacs-lattice-test--pages nil
    (let* ((good (concat cmacs-lattice-socket ".frame-abc"))
           (link (concat cmacs-lattice-socket ".frame-link"))
           (other (expand-file-name "other" (file-name-directory
                                             cmacs-lattice-socket)))
           (coding-system-for-write 'binary)
           (pixels (apply #'unibyte-string
                          (cl-loop repeat 8 append '(1 2 3 255))))
           (frame (lambda (path w h stride)
                    (cmacs-lattice--frame cmacs-lattice--handle path w h
                                          stride 100))))
      (write-region pixels nil good nil 'quiet)
      (write-region pixels nil other nil 'quiet)
      (make-symbolic-link other link)
      (should (equal (funcall frame good 4 2 16)
                     (concat "P6\n4 2\n255\n"
                             (apply #'unibyte-string
                                    (cl-loop repeat 8 append '(1 2 3))))))
      (should-not (funcall frame other 4 2 16))
      (should-not (funcall frame link 4 2 16))
      (should-not (funcall frame good 4 3 16))
      (should-not (funcall frame good 4 2 8))
      (should-not (funcall frame good 0 0 0))
      (should-not (funcall frame (concat good "/../../x") 4 2 16)))))

(ert-deftest cmacs-lattice-test-call ()
  "Another call server is joined only after a yes, and that one only."
  (let ((agreed nil))
    (cmacs-lattice-test--pages
        (list (cons "call.join"
                    (lambda (params)
                      (setq agreed (alist-get 'server params))
                      (unless agreed
                        '(:error (code . -33011)
                                 (message . "The call is on another server")
                                 )))))
      (let ((page (cmacs-lattice-call "!r:x" "@me:x")))
        (cmacs-lattice-test--event
         "call.state" '((account . "@me:x") (room . "!r:x")
                        (call (state . "idle") (server . "https://sfu.y"))))
        (cmacs-lattice-test--page page "Join")
        (cl-letf (((symbol-function 'yes-or-no-p) #'always))
          (cmacs-lattice-test--press page "Join")
          (cmacs-lattice-test--wait (lambda () agreed)))
        (should (equal agreed "https://sfu.y"))
        (cmacs-lattice-test--event
         "call.state"
         '((account . "@me:x") (room . "!r:x")
           (call (state . "connected") (encrypted . t)
                 (participants . [((key . "k") (user_id . "@a:x")
                                   (name . "Ann") (encrypted . t))]))))
        (cmacs-lattice-test--page page "Ann")
        (cmacs-lattice-test--page page "connected, encrypted")
        ;; closing the page leaves the call
        (with-current-buffer page
          (cl-letf (((symbol-function 'yes-or-no-p) #'always))
            (kill-buffer page)))
        (cmacs-lattice-test--wait
         (lambda () (member "call.leave" (cmacs-lattice-test--methods))))))))

(ert-deftest cmacs-lattice-test-frame-is-answered ()
  "A picture nobody looks at is answered too, or the daemon would wait."
  (cmacs-lattice-test--with nil
    (cmacs-lattice-test--say
     '((jsonrpc . "2.0") (id . 90) (method . "call.frame")
       (params (account . "@me:x") (room . "!r:x") (key . "k"))))
    (cmacs-lattice-test--wait
     (lambda () (cl-find-if (lambda (m) (and (not (alist-get 'method m))
                                             (eql 90 (alist-get 'id m))
                                             (assq 'result m)))
                            cmacs-lattice-test--asked)))))

(ert-deftest cmacs-lattice-test-lock ()
  "The lock takes the messages away and gives back what was written."
  (let* ((state (make-temp-file "cl" t))
         (process-environment (cons (concat "XDG_STATE_HOME=" state)
                                    process-environment))
         (pin "2468"))
    (unwind-protect
        (cmacs-lattice-test--writing
          (cl-letf (((symbol-function 'read-passwd)
                     (lambda (&rest _) (copy-sequence pin)))
                    ((symbol-function 'sleep-for) #'ignore))
            (cmacs-lattice-set-pin)
            (should (= (file-modes (cmacs-lattice-user--pin-file)) #o600))
            (insert "unsent")
            (cmacs-lattice-lock)
            (should-not (buffer-live-p buffer))
            (cmacs-lattice-test--wait
             (lambda () (alist-get 'locked (cmacs-lattice-test--params
                                            "client.state"))))
            (setq pin "1111")
            (should-error (cmacs-lattice-open-room "!r:x") :type 'user-error)
            (should-not (cmacs-lattice-chat--buffers nil nil))
            (setq pin "2468")
            (cmacs-lattice-unlock)
            (with-current-buffer (car (cmacs-lattice-chat--buffers nil nil))
              (should (equal (cmacs-lattice-chat--input-string) "unsent")))))
      (setq cmacs-lattice-locked nil cmacs-lattice-user--reopen nil)
      (delete-directory state t))))

(ert-deftest cmacs-lattice-test-slash-commands ()
  "A command of this client opens something and is not sent."
  (cmacs-lattice-test--pages nil
    (let ((chat (cmacs-lattice-test--open)))
      (set-buffer chat)
      (goto-char (point-max))
      (insert "/searchall from:alice")
      (cmacs-lattice-chat-send)
      (cmacs-lattice-test--wait
       (lambda () (cmacs-lattice-test--params "query.run")))
      (should-not (cmacs-lattice-test--params "chat.text"))
      (set-buffer chat)
      (goto-char (point-max))
      (insert "/me waves")
      (cmacs-lattice-chat-send)
      (cmacs-lattice-test--wait
       (lambda () (equal "/me waves"
                         (alist-get 'text (cmacs-lattice-test--params
                                           "chat.text"))))))))

(ert-deftest cmacs-lattice-test-menus-name-commands ()
  "Every entry of the menus is a command, and no two share their keys."
  (dolist (table (list cmacs-lattice-menu--chat cmacs-lattice-menu--rooms))
    (let ((seen nil))
      (dolist (entry table)
        (should-not (member (car entry) seen))
        (push (car entry) seen)
        (when (nth 2 entry) (should (commandp (nth 2 entry)))))))
  (should (commandp 'cmacs-lattice-menu-chat))
  (should (commandp 'cmacs-lattice-menu-rooms)))

(ert-deftest cmacs-lattice-test-own-program ()
  "The lattice in the checkout is used before one on PATH."
  (let ((built (expand-file-name "../../deps/lattice/build/release/lattice"
                                 (file-name-directory
                                  (locate-library "cmacs-lattice")))))
    (skip-unless (file-executable-p built))
    (should (equal (cmacs-lattice--program) built))
    (let ((cmacs-lattice-program "/x/lattice"))
      (should (equal (cmacs-lattice--program) "/x/lattice")))))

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
