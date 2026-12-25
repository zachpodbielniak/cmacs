;;; cmacs-ai-stream-tests.el --- one request, one end  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; What a request to a model promises: exactly one `:end' or `:error',
;; whatever the provider and the network do and in whatever order; one
;; request at a time on a client; a cancel that reaches what is running;
;; a history no provider refuses.
;;
;; Each case runs in a child Emacs against a server this file plays on
;; loopback.  What they guard against was freed memory, which takes the
;; process with it.
;;
;; NOTHING HERE MAY REACH A REAL SERVICE.  A client reads its address and
;; key from the environment when nothing else was set, so the child is
;; started with both set, to loopback and to no key at all, and does
;; nothing unless it finds them so.

;;; Code:

(require 'cl-lib)
(require 'ert)

(declare-function cmacs-ai-client-new "cmacs-ai-client.c")
(declare-function cmacs-ai-client-set-system-prompt "cmacs-ai-client.c")
(declare-function cmacs-ai-session-new "cmacs-ai-session.c")
(declare-function cmacs-ai-session-free "cmacs-ai-session.c")
(declare-function cmacs-ai-session-append-message "cmacs-ai-session.c")
(declare-function cmacs-ai-session-message-count "cmacs-ai-session.c")
(declare-function cmacs-ai-chat-stream "cmacs-ai-stream.c")
(declare-function cmacs-ai-chat-cancel "cmacs-ai-stream.c")
(declare-function cmacs-ai-tools-new "cmacs-ai-tools.c")
(declare-function cmacs-ai-tools-register "cmacs-ai-tools.c")
(declare-function cmacs-ai-tools-run-async "cmacs-ai-tools.c")
(declare-function cmacs-ai-tools-register-mcp-bridge "cmacs-ai-tools.c")
(defvar cmacs-ai-history-limit)

(defconst cmacs-ai-stream-tests--file
  (replace-regexp-in-string "\\.elc\\'" ".el"
                            (or load-file-name buffer-file-name
                                (bound-and-true-p byte-compile-current-file)
                                "cmacs-ai-stream-tests.el"))
  "This file, for the child to load.")

;;;; In the child

(defvar cmacs-ai-stream-tests--answers nil
  "What the server says to each request, first one first.
A string is sent as it is and the connection closed; `hold' never
answers.")
(defvar cmacs-ai-stream-tests--bodies nil "Request bodies, newest first.")
(defvar cmacs-ai-stream-tests--heads nil "Request heads, newest first.")
(defvar cmacs-ai-stream-tests--got nil "Payloads, newest first.")

(defun cmacs-ai-stream-tests--filter (proc text)
  "Collect TEXT of the request on PROC and answer it when it is whole."
  (let ((all (concat (process-get proc 'text) text)))
    (process-put proc 'text all)
    (when-let* ((end (string-search "\r\n\r\n" all))
                ((not (process-get proc 'answered)))
                (body (substring all (+ end 4)))
                ((>= (string-bytes body)
                     (if (string-match "^content-length: *\\([0-9]+\\)"
                                       (downcase (substring all 0 end)))
                         (string-to-number (match-string 1 all))
                       0))))
      (process-put proc 'answered t)
      (push body cmacs-ai-stream-tests--bodies)
      (push (substring all 0 end) cmacs-ai-stream-tests--heads)
      (let ((answer (pop cmacs-ai-stream-tests--answers)))
        (when (stringp answer)
          (process-send-string proc answer)
          ;; Later, so that what was sent is read before the end is seen.
          (run-at-time 0.3 nil #'delete-process proc))))))

(defun cmacs-ai-stream-tests--sse (events &optional missing)
  "An HTTP answer of the server-sent EVENTS, each a JSON object.
MISSING is how many bytes of the promised length never come."
  (let ((body (mapconcat
               (lambda (event)
                 (format "event: %s\ndata: %s\n\n"
                         (alist-get 'type event) (json-serialize event)))
               events "")))
    (format "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
            (+ (string-bytes body) (or missing 0)) body)))

(defun cmacs-ai-stream-tests--said (text &optional unfinished)
  "Claude's events for the answer TEXT, cut short when UNFINISHED."
  (append
   `(((type . "message_start")
      (message . ((id . "m1") (role . "assistant") (model . "claude-test")
                  (content . []) (usage . ((input_tokens . 1)
                                           (output_tokens . 1))))))
     ((type . "content_block_start") (index . 0)
      (content_block . ((type . "text") (text . ""))))
     ((type . "content_block_delta") (index . 0)
      (delta . ((type . "text_delta") (text . ,text))))
     ((type . "content_block_stop") (index . 0)))
   (unless unfinished
     '(((type . "message_delta") (delta . ((stop_reason . "end_turn")))
        (usage . ((output_tokens . 2))))
       ((type . "message_stop"))))))

(defun cmacs-ai-stream-tests--json (object)
  "An HTTP answer that is the JSON OBJECT."
  (let ((body (json-serialize object)))
    (format "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
            (string-bytes body) body)))

(defun cmacs-ai-stream-tests--spin (predicate &optional seconds)
  "Wait for PREDICATE, at most SECONDS (5); return what it says."
  (let ((deadline (+ (float-time) (or seconds 5))))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (funcall predicate)))

(defun cmacs-ai-stream-tests--ends ()
  "How many payloads that end a request have come."
  (cl-count-if (lambda (p) (memq (car-safe p) '(:end :error)))
               cmacs-ai-stream-tests--got))

(defun cmacs-ai-stream-tests--hear (payload)
  "Keep PAYLOAD."
  (push payload cmacs-ai-stream-tests--got))

(defun cmacs-ai-stream-tests--child (case)
  "Play the server, run the function CASE, and print what it returns."
  (let ((url (or (getenv "ANTHROPIC_BASE_URL") "")))
    (unless (and (string-match "\\`http://127\\.0\\.0\\.1:\\([0-9]+\\)\\'" url)
                 (equal (getenv "ANTHROPIC_API_KEY") "not-a-key"))
      (error "Not started by the suite: this would reach a real service"))
    (make-network-process
     :name "cmacs-ai-stream-test" :server t :host "127.0.0.1"
     :service (string-to-number (match-string 1 url))
     :family 'ipv4 :coding 'binary :noquery t
     :filter #'cmacs-ai-stream-tests--filter)
    (princ (format "\nRESULT %S\n" (funcall case)))))

(defun cmacs-ai-stream-tests--case-error-after-end ()
  "The answer is complete, and then the connection breaks."
  (setq cmacs-ai-stream-tests--answers
        (list (cmacs-ai-stream-tests--sse
               (cmacs-ai-stream-tests--said "hello") 500)))
  (let ((session (cmacs-ai-session-new (cmacs-ai-client-new 'claude))))
    (cmacs-ai-chat-stream session "hi" #'cmacs-ai-stream-tests--hear)
    (cmacs-ai-stream-tests--spin
     (lambda () (> (cmacs-ai-stream-tests--ends) 0)))
    ;; Long enough for a second one to come, and for freed memory to be
    ;; put to use.
    (cmacs-ai-stream-tests--spin #'ignore 0.5)
    (garbage-collect)
    (list (cmacs-ai-stream-tests--ends)
          (plist-get (cdr (assq :end cmacs-ai-stream-tests--got)) :text)
          (cmacs-ai-session-message-count session))))

(defun cmacs-ai-stream-tests--case-system ()
  "The instructions of the client are in a streamed request."
  (setq cmacs-ai-stream-tests--answers
        (list (cmacs-ai-stream-tests--sse
               (cmacs-ai-stream-tests--said "hello"))))
  (let ((client (cmacs-ai-client-new 'claude)))
    (cmacs-ai-client-set-system-prompt client "Answer in rhyme.")
    (cmacs-ai-chat-stream (cmacs-ai-session-new client) "hi"
                          #'cmacs-ai-stream-tests--hear)
    (cmacs-ai-stream-tests--spin
     (lambda () (> (cmacs-ai-stream-tests--ends) 0)))
    (let ((system (alist-get 'system
                             (json-parse-string
                              (car cmacs-ai-stream-tests--bodies)
                              :object-type 'alist))))
      (and (string-search "Answer in rhyme." (format "%S" system)) t))))

(defun cmacs-ai-stream-tests--case-config ()
  "What Lisp sets is what is sent, by a client made before or after."
  (let* ((env (getenv "ANTHROPIC_BASE_URL"))
         (before (cmacs-ai-client-new 'claude))
         (ask (lambda (client)
                (setq cmacs-ai-stream-tests--got nil
                      cmacs-ai-stream-tests--heads nil
                      cmacs-ai-stream-tests--answers
                      (list (cmacs-ai-stream-tests--sse
                             (cmacs-ai-stream-tests--said "hello"))))
                (cmacs-ai-chat-stream (cmacs-ai-session-new client) "hi"
                                      #'cmacs-ai-stream-tests--hear)
                (cmacs-ai-stream-tests--spin
                 (lambda () (> (cmacs-ai-stream-tests--ends) 0)))
                (let ((head (downcase (or (car cmacs-ai-stream-tests--heads) "")))
                      (case-fold-search nil))
                  (list (and (string-match "\\`post \\([^ ]*\\)" head)
                             (string-prefix-p "/set-here/" (match-string 1 head)))
                        (and (string-match "^x-api-key: *\\([^\r\n]*\\)" head)
                             (match-string 1 head))))))
         (first (funcall ask before))
         (reader (equal env (cmacs-ai-config-base-url 'claude))))
    (cmacs-ai-config-set-base-url 'claude (concat env "/set-here"))
    (cmacs-ai-config-set-api-key 'claude "set-from-lisp")
    (let ((old (funcall ask before))
          (new (funcall ask (cmacs-ai-client-new 'claude)))
          (said (equal (concat env "/set-here")
                       (cmacs-ai-config-base-url 'claude)))
          one-shot)
      ;; A one-shot call blocks, so this Emacs cannot also answer it: it
      ;; is sent where nobody listens, and has to say so at once.
      (cmacs-ai-config-set-base-url 'claude "http://127.0.0.1:9")
      (setq one-shot
            (condition-case err
                (progn (cmacs-ai-prompt-sync "hi" 'claude) 'answered)
              (error (and (string-match-p "127\\.0\\.0\\.1\\|onnect"
                                          (error-message-string err))
                          'refused))))
      (cmacs-ai-config-set-base-url 'claude nil)
      (cmacs-ai-config-set-api-key 'claude nil)
      (list first reader old new said one-shot (funcall ask before)))))

(defun cmacs-ai-stream-tests--case-no-end ()
  "The body stops, politely, before the message does."
  (setq cmacs-ai-stream-tests--answers
        (list (cmacs-ai-stream-tests--sse
               (cmacs-ai-stream-tests--said "hel" t))))
  (let ((session (cmacs-ai-session-new (cmacs-ai-client-new 'claude))))
    (cmacs-ai-chat-stream session "hi" #'cmacs-ai-stream-tests--hear)
    (cmacs-ai-stream-tests--spin
     (lambda () (> (cmacs-ai-stream-tests--ends) 0)))
    (cmacs-ai-stream-tests--spin #'ignore 0.3)
    (cmacs-ai-stream-tests--ends)))

(defun cmacs-ai-stream-tests--case-one-at-a-time ()
  "A second message while an answer is awaited, then a cancel."
  (setq cmacs-ai-stream-tests--answers
        (list 'hold (cmacs-ai-stream-tests--sse
                     (cmacs-ai-stream-tests--said "second"))))
  (let ((session (cmacs-ai-session-new (cmacs-ai-client-new 'claude)))
        first second refused count)
    (cmacs-ai-chat-stream session "one" (lambda (p) (push p first)))
    (cmacs-ai-stream-tests--spin (lambda () cmacs-ai-stream-tests--bodies))
    (setq count (cmacs-ai-session-message-count session)
          refused (condition-case nil
                      (progn (cmacs-ai-chat-stream session "two" #'ignore) nil)
                    (cmacs-ai-error t))
          count (= count (cmacs-ai-session-message-count session)))
    (cmacs-ai-chat-cancel session)
    (cmacs-ai-stream-tests--spin (lambda () (assq :error first)))
    (cmacs-ai-chat-stream session "three" (lambda (p) (push p second)))
    (cmacs-ai-stream-tests--spin (lambda () (assq :end second)))
    (list refused count
          (length (cl-remove-if-not
                   (lambda (p) (memq (car-safe p) '(:end :error))) first))
          (plist-get (cdr (assq :end second)) :text)
          ;; Nothing of the second answer was given to the first request.
          (assq :delta first))))

(defun cmacs-ai-stream-tests--tool-use (id)
  "Claude's whole answer that calls the tool `probe' as ID."
  (cmacs-ai-stream-tests--json
   `((id . "m") (type . "message") (role . "assistant") (model . "claude-test")
     (content . [((type . "tool_use") (id . ,id) (name . "probe")
                  (input . ,(make-hash-table)))])
     (stop_reason . "tool_use")
     (usage . ((input_tokens . 1) (output_tokens . 1))))))

(defun cmacs-ai-stream-tests--case-cancel-tool-run ()
  "A tool run that is cancelled from inside its first tool call."
  (setq cmacs-ai-stream-tests--answers
        (list (cmacs-ai-stream-tests--tool-use "t1")
              (cmacs-ai-stream-tests--tool-use "t2")))
  (let ((session (cmacs-ai-session-new (cmacs-ai-client-new 'claude)))
        (executor (cmacs-ai-tools-new))
        (calls 0) result)
    (cmacs-ai-tools-register
     executor "probe" "Probe"
     (cons nil (lambda (&rest _)
                 (cl-incf calls)
                 (cmacs-ai-chat-cancel session)
                 "done")))
    (cmacs-ai-session-append-message session 'user "go")
    (cmacs-ai-tools-run-async session executor (lambda (r) (push r result)))
    (cmacs-ai-stream-tests--spin (lambda () result))
    (cmacs-ai-stream-tests--spin #'ignore 0.3)
    (list calls (length cmacs-ai-stream-tests--bodies)
          (mapcar #'car result))))

(defun cmacs-ai-stream-tests--case-trim ()
  "A history cut to a limit that falls inside a tool exchange."
  (let* ((cmacs-ai-history-limit 4)
         (session (cmacs-ai-session-new (cmacs-ai-client-new 'claude)))
         (executor (cmacs-ai-tools-new)) result)
    (cmacs-ai-tools-register
     executor "probe" "Probe" (cons nil (lambda (&rest _) "done")))
    (dolist (turn '((user . "old") (assistant . "older answer")
                    (user . "go")))
      (cmacs-ai-session-append-message session (car turn) (cdr turn)))
    (setq cmacs-ai-stream-tests--answers
          (append (mapcar #'cmacs-ai-stream-tests--tool-use '("t1" "t2" "t3"))
                  (list (cmacs-ai-stream-tests--json
                         '((id . "m") (type . "message") (role . "assistant")
                           (model . "claude-test")
                           (content . [((type . "text") (text . "finished"))])
                           (stop_reason . "end_turn")
                           (usage . ((input_tokens . 1)
                                     (output_tokens . 1))))))))
    (cmacs-ai-tools-run-async session executor (lambda (r) (setq result r)))
    (cmacs-ai-stream-tests--spin (lambda () result))
    ;; What the next request opens with.
    (setq cmacs-ai-stream-tests--answers (list 'hold)
          cmacs-ai-stream-tests--bodies nil)
    (cmacs-ai-chat-stream session "next" #'ignore)
    (cmacs-ai-stream-tests--spin (lambda () cmacs-ai-stream-tests--bodies))
    (let* ((messages (alist-get 'messages
                                (json-parse-string
                                 (car cmacs-ai-stream-tests--bodies)
                                 :object-type 'alist)))
           (first (aref messages 0)))
      (list (car result) (length messages) (alist-get 'role first)
            (and (string-search "tool_result" (format "%S" first)) t)))))

(defun cmacs-ai-stream-tests--case-array-items ()
  "What the model is told of a bridged tool that takes an array."
  (setq cmacs-ai-stream-tests--answers (list 'hold))
  (let ((session (cmacs-ai-session-new (cmacs-ai-client-new 'claude)))
        (executor (cmacs-ai-tools-new)))
    (cmacs-ai-tools-register-mcp-bridge executor '("^gi_call$"))
    (cmacs-ai-session-append-message session 'user "go")
    (cmacs-ai-tools-run-async session executor #'ignore)
    (cmacs-ai-stream-tests--spin (lambda () cmacs-ai-stream-tests--bodies))
    (let ((tool (cl-find "gi_call"
                         (alist-get 'tools
                                    (json-parse-string
                                     (car cmacs-ai-stream-tests--bodies)
                                     :object-type 'alist))
                         :key (lambda (tool) (alist-get 'name tool))
                         :test #'equal)))
      (let-alist tool
        (list .input_schema.properties.args.type
              .input_schema.properties.args.items.type)))))

;;;; In the suite

(defun cmacs-ai-stream-tests--run (case)
  "Run the function CASE in a child Emacs and return what it returned."
  (let* ((home (make-temp-file "cmacs-ai-stream" t))
         ;; A port that is free now, for the child to listen on.
         (probe (make-network-process
                 :name "port" :server t :host "127.0.0.1" :service t
                 :family 'ipv4 :noquery t))
         (port (process-contact probe :service))
         (process-environment
          (append (list (concat "HOME=" home) (concat "XDG_CONFIG_HOME=" home)
                        (concat "XDG_STATE_HOME=" home)
                        (format "ANTHROPIC_BASE_URL=http://127.0.0.1:%d" port)
                        "ANTHROPIC_API_KEY=not-a-key"
                        "DISPLAY" "WAYLAND_DISPLAY" "http_proxy" "https_proxy"
                        "all_proxy" "HTTP_PROXY" "HTTPS_PROXY" "ALL_PROXY")
                  process-environment)))
    (delete-process probe)
    (unwind-protect
        (with-temp-buffer
          (let ((status
                 (call-process
                  (expand-file-name invocation-name invocation-directory)
                  nil t nil "--batch" "-Q" "-l" cmacs-ai-stream-tests--file
                  "--eval" (format "(cmacs-ai-stream-tests--child #'%s)" case))))
            (goto-char (point-min))
            (unless (and (equal 0 status)
                         (re-search-forward "^RESULT " nil t))
              (ert-fail (list "the child ended with" status (buffer-string))))
            (read (current-buffer))))
      (delete-directory home t))))

(ert-deftest cmacs-ai-stream-an-error-after-the-end-changes-nothing ()
  "An answer that is complete stays one when its connection then fails.
The request used to be freed at the first and used again at the second."
  (skip-unless (fboundp 'cmacs-ai-chat-stream))
  (should (equal '(1 "hello" 2)
                 (cmacs-ai-stream-tests--run
                  'cmacs-ai-stream-tests--case-error-after-end))))

(ert-deftest cmacs-ai-stream-uses-the-key-and-address-set-from-lisp ()
  "`cmacs-ai-config-set-api-key' and its sibling reach every client.
They set the shared configuration and each client had one of its own."
  (skip-unless (fboundp 'cmacs-ai-config-base-url))
  (should (equal '((nil "not-a-key") t (t "set-from-lisp") (t "set-from-lisp")
                   t refused (nil "not-a-key"))
                 (cmacs-ai-stream-tests--run
                  'cmacs-ai-stream-tests--case-config))))

(ert-deftest cmacs-ai-stream-sends-the-system-prompt ()
  "A streamed turn over HTTP carries the client's instructions."
  (skip-unless (fboundp 'cmacs-ai-chat-stream))
  (should (eq t (cmacs-ai-stream-tests--run
                 'cmacs-ai-stream-tests--case-system))))

(ert-deftest cmacs-ai-stream-that-just-stops-still-ends ()
  "A caller hears of a stream that closed without finishing, once."
  (skip-unless (fboundp 'cmacs-ai-chat-stream))
  (should (equal 1 (cmacs-ai-stream-tests--run
                    'cmacs-ai-stream-tests--case-no-end))))

(ert-deftest cmacs-ai-stream-one-request-at-a-time ()
  "A second request is refused and leaves no trace; a cancel makes room."
  (skip-unless (fboundp 'cmacs-ai-chat-stream))
  (should (equal '(t t 1 "second" nil)
                 (cmacs-ai-stream-tests--run
                  'cmacs-ai-stream-tests--case-one-at-a-time))))

(ert-deftest cmacs-ai-stream-cancel-stops-a-tool-run ()
  "Cancelling a tool run ends it: no further call and no further request."
  (skip-unless (fboundp 'cmacs-ai-tools-run-async))
  (should (equal '(1 1 (:error))
                 (cmacs-ai-stream-tests--run
                  'cmacs-ai-stream-tests--case-cancel-tool-run))))

(ert-deftest cmacs-ai-stream-trimmed-history-opens-with-the-user ()
  "Trimming keeps whole exchanges, over the limit if it has to."
  (skip-unless (fboundp 'cmacs-ai-tools-run-async))
  ;; go, three calls with their results, the answer, and `next'.
  (should (equal '(:text 9 "user" nil)
                 (cmacs-ai-stream-tests--run
                  'cmacs-ai-stream-tests--case-trim))))

(ert-deftest cmacs-ai-stream-a-bridged-array-says-what-it-holds ()
  "The `items' of an array parameter reach the model."
  (skip-unless (and (fboundp 'cmacs-ai-tools-register-mcp-bridge)
                    (bound-and-true-p IS-CMACS-GI)))
  (should (equal '("array" "string")
                 (cmacs-ai-stream-tests--run
                  'cmacs-ai-stream-tests--case-array-items))))

(provide 'cmacs-ai-stream-tests)
;;; cmacs-ai-stream-tests.el ends here
