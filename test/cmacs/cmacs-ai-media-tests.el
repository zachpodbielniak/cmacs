;;; cmacs-ai-media-tests.el --- ERT tests for the media services  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Every request goes to a server in this Emacs, on loopback.  Nothing
;; here can reach a service: a client with no URL of its own is never
;; made, and the credentials are made up.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs nil 'noerror)
(eval-and-compile
  (when (fboundp 'cmacs-ai-media--client)
    (require 'cmacs-ai-media)
    (require 'cmacs-ai-media-tools)))

(defvar cmacs-ai-media--jobs)
(defvar cmacs-ai-media--loaded)
(defvar cmacs-ai-media--timer)
(defvar cmacs-ai-media--clients)
(defvar cmacs-ai-media-state-file)
(defvar cmacs-ai-media-directory)
(defvar cmacs-ai-media-urls)
(defvar cmacs-ai-media-comfyui-url)
(defvar cmacs-ai-media-comfyui-workflow)
(defvar cmacs-ai-media-finished-functions)
(defvar cmacs-ai-media-max-pending-per-owner)
(defvar cmacs-ai-media--kept)
(defvar cmacs-brigade-current-call)
(defvar cmacs-brigade-auto-approve)

;;;; A service on loopback

(defvar cmacs-ai-media-tests--seen nil "Requests, newest first: (METHOD PATH BODY HEADERS).")
(defvar cmacs-ai-media-tests--answer nil
  "Function of METHOD and PATH: (STATUS . BODY), or `drop' to hang up.")

(defun cmacs-ai-media-tests--filter (proc text)
  "Collect TEXT of the request on PROC, and answer when it is whole."
  (let ((all (concat (process-get proc 'text) text)))
    (process-put proc 'text all)
    (when-let* ((end (string-search "\r\n\r\n" all)))
      (let* ((head (substring all 0 end))
             (length (if (string-match "^[Cc]ontent-[Ll]ength: *\\([0-9]+\\)" head)
                         (string-to-number (match-string 1 head)) 0))
             (body (substring all (+ end 4))))
        (when (>= (string-bytes body) length)
          (string-match "\\`\\([A-Z]+\\) \\([^ ]+\\)" head)
          (let* ((method (match-string 1 head)) (path (match-string 2 head))
                 (answer (progn
                           (push (list method path body head) cmacs-ai-media-tests--seen)
                           (funcall cmacs-ai-media-tests--answer method path))))
            (if (eq answer 'drop)
                (delete-process proc)
              (process-send-string
               proc (format "HTTP/1.1 %d X\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                            (car answer) (string-bytes (cdr answer)) (cdr answer)))
              (process-send-eof proc))))))))

(defmacro cmacs-ai-media-tests--with-server (answer &rest body)
  "Run BODY with every service on loopback, answering as ANSWER says."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "cmacs-ai-media" t))
          (cmacs-ai-media-tests--seen nil)
          (cmacs-ai-media-tests--answer ,answer)
          (server (make-network-process
                   :name "cmacs-ai-media-test" :server t :host "127.0.0.1" :service t
                   :family 'ipv4 :coding 'binary :noquery t
                   :filter #'cmacs-ai-media-tests--filter))
          (url (format "http://127.0.0.1:%d" (process-contact server :service)))
          (cmacs-ai-media--jobs nil) (cmacs-ai-media--loaded nil)
          (cmacs-ai-media--timer nil) (cmacs-ai-media--clients nil)
          (cmacs-ai-media-finished-functions nil)
          (cmacs-ai-media-state-file (expand-file-name "state/jobs.json" dir))
          (cmacs-ai-media-directory (expand-file-name "media" dir))
          (cmacs-ai-media-comfyui-url url)
          (cmacs-ai-media-comfyui-workflow nil)
          (cmacs-ai-media-urls (list (cons 'meshy url) (cons 'pixellab url)
                                     (cons 'higgsfield url))))
     (cl-letf (((symbol-function 'cmacs-ai-media--secret)
                (lambda (service) (and (not (eq service 'comfyui))
                                       (cons "key-id" "sk-test-secret")))))
       (unwind-protect (progn ,@body)
         (cmacs-ai-media-forget-clients)
         (when (timerp cmacs-ai-media--timer) (cancel-timer cmacs-ai-media--timer))
         (delete-process server)
         (delete-directory dir t)))))

(defun cmacs-ai-media-tests--until (predicate)
  "Wait for PREDICATE, at most a few seconds."
  (let ((n 0))
    (while (and (not (funcall predicate)) (< n 300))
      (accept-process-output nil 0.02)
      (cl-incf n))
    (or (funcall predicate) (ert-fail (list "never" predicate cmacs-ai-media-tests--seen)))))

(defun cmacs-ai-media-tests--posts ()
  "How many requests that ask for something were made."
  (cl-count "POST" cmacs-ai-media-tests--seen :key #'car :test #'equal))

(defmacro cmacs-ai-media-tests--as-user (answer &rest body)
  "Run BODY as the approval command, with ANSWER given to its question."
  (declare (indent 1))
  `(let ((noninteractive nil) (inhibit-interaction nil)
         (this-command 'cmacs-ai-media-approve) (executing-kbd-macro nil)
         (asked nil))
     (cl-letf (((symbol-function 'yes-or-no-p)
                (lambda (q) (setq asked q) ,answer)))
       ,@body
       asked)))

(defmacro cmacs-ai-media-tests--deftest (name doc &rest body)
  "Define test NAME, documented DOC, of BODY."
  (declare (indent 1))
  `(ert-deftest ,(intern (format "cmacs-ai-media-test-%s" name)) ()
     ,doc
     (skip-unless (fboundp 'cmacs-ai-media--client))
     ,@body))

(defmacro cmacs-ai-media-tests--deftest-live (name doc &rest body)
  "Define test NAME, documented DOC, of BODY, which says yes to something.
The C half asks nobody in batch, and no Lisp binding of `noninteractive'
changes its mind, so these run in an Emacs on a terminal:
`cmacs-ai-media-test-on-a-terminal' starts one."
  (declare (indent 1))
  `(unless noninteractive
     (ert-deftest ,(intern (format "cmacs-ai-media-live-%s" name)) ()
       ,doc
       (skip-unless (fboundp 'cmacs-ai-media--client))
       ,@body)))

(defun cmacs-ai-media-tests--meshy (method path)
  "Meshy, agreeing with everything."
  (cond ((equal method "POST") '(202 . "{\"result\":\"018a-task\"}"))
        ((string-search "/files/" path) '(200 . "GLBBYTES"))
        (t (cons 200 (format "{\"id\":\"018a-task\",\"status\":\"SUCCEEDED\",\"model_urls\":{\"glb\":\"%s/files/model.glb?sig=1\"},\"consumed_credits\":20}"
                             (cdr (assq 'meshy cmacs-ai-media-urls)))))))

(defconst cmacs-ai-media-tests--graph
  "{\"3\":{\"class_type\":\"KSampler\",\"inputs\":{\"seed\":\"{{seed}}\",\"text\":\"{{prompt}}\"}},\"9\":{\"class_type\":\"SaveImage\",\"inputs\":{}}}")

;;;; The gate

(cmacs-ai-media-tests--deftest raw-submit-refuses
  "The primitive submits nothing to a service that charges without a token."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (dolist (service '(meshy pixellab higgsfield))
      (let ((client (cmacs-ai-media--client-for service)))
        (dolist (token '(nil "" "made-up"))
          (should-error (cmacs-ai-media--submit client "text-to-3d" "a chair" nil
                                                token #'ignore)))))
    (accept-process-output nil 0.1)
    (should-not cmacs-ai-media-tests--seen)))

(cmacs-ai-media-tests--deftest approval-needs-a-person
  "In batch, in a tool call, in a macro, or out of its command: no question."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((client (cmacs-ai-media--client-for 'meshy)) (asked nil))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) (setq asked t))))
        (dolist (env '((t nil cmacs-ai-media-approve nil)     ; batch
                       (nil t cmacs-ai-media-approve nil)     ; a tool call, an RPC
                       (nil nil execute-extended-command nil) ; some other command
                       (nil nil cmacs-ai-media-approve [?a]))) ; a keyboard macro
          (pcase-let ((`(,batch ,inhibit ,command ,macro) env))
            (let ((noninteractive batch) (inhibit-interaction inhibit)
                  (this-command command) (executing-kbd-macro macro))
              (should-error (cmacs-ai-media--approve client "text-to-3d" "a chair"
                                                     nil "20 credits")))))
        (should-not asked)))))

(cmacs-ai-media-tests--deftest-live approval-names-the-request
  "The question is made from the request, whatever the caller says."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((q (cmacs-ai-media-tests--as-user nil
               (should-not (cmacs-ai-media--approve
                            (cmacs-ai-media--client-for 'meshy) "text-to-3d"
                            (make-string 200 ?x) nil "20 credits")))))
      (should (string-search "20 credits" q))
      (should (string-search "meshy" q))
      (should (string-search "text-to-3d" q))
      (should (string-search "xxx..." q)))))

(cmacs-ai-media-tests--deftest-live token-is-for-one-request-once
  "Another prompt, model, parameter or server voids it, and so does use."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((client (cmacs-ai-media--client-for 'meshy)) token)
      (dolist (other '(("text-to-3d" "a table" "{\"a\":1}")
                       ("image-to-3d" "a chair" "{\"a\":1}")
                       ("text-to-3d" "a chair" "{\"a\":2}")
                       ("text-to-3d" "a chair" nil)
                       ;; The same characters, cut elsewhere.
                       ("text-to-3da" " chair" "{\"a\":1}")))
        (cmacs-ai-media-tests--as-user t
          (setq token (cmacs-ai-media--approve client "text-to-3d" "a chair"
                                               "{\"a\":1}" "x")))
        (should (stringp token))
        (should-error (apply #'cmacs-ai-media--submit client
                             (append other (list token #'ignore))))
        ;; A token that was offered for the wrong thing is gone.
        (should-error (cmacs-ai-media--submit client "text-to-3d" "a chair"
                                              "{\"a\":1}" token #'ignore)))
      ;; For another service, at another address.
      (cmacs-ai-media-tests--as-user t
        (setq token (cmacs-ai-media--approve client "text-to-3d" "a chair" nil "x")))
      (should-error (cmacs-ai-media--submit
                     (cmacs-ai-media--client 'meshy '(:url "http://127.0.0.1:9" :key "k"))
                     "text-to-3d" "a chair" nil token #'ignore))
      (should (zerop (cmacs-ai-media-tests--posts)))
      ;; For what it was for: once.
      (cmacs-ai-media-tests--as-user t
        (setq token (cmacs-ai-media--approve client "text-to-3d" "a chair" nil "x")))
      (let (answer)
        (cmacs-ai-media--submit client "text-to-3d" "a chair" nil token
                                (lambda (a) (setq answer a)))
        (cmacs-ai-media-tests--until (lambda () answer))
        (should (plist-get answer :id)))
      (should-error (cmacs-ai-media--submit client "text-to-3d" "a chair" nil token
                                            #'ignore)))))

(cmacs-ai-media-tests--deftest create-only-asks
  "Making a paid job sends nothing but a question about its price."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "a chair")))
      (accept-process-output nil 0.1)
      (should (eq 'pending (cmacs-ai-media-job-state job)))
      ;; A preview, which is one charge and not two.
      (should (equal "20 credits" (cmacs-ai-media-job-price job)))
      (should-not cmacs-ai-media-tests--seen)
      (should-error (let ((noninteractive nil) (inhibit-interaction t))
                      (cmacs-ai-media-approve (cmacs-ai-media-job-id job))))
      (should-error (cmacs-ai-media-approve (cmacs-ai-media-job-id job)))
      (should (eq 'pending (cmacs-ai-media-job-state job))))))

(cmacs-ai-media-tests--deftest-live approve-submit-poll-download
  "The whole of it: asked, sent once, polled, downloaded."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "image-to-3d" nil
                                      :params '((image_url . "data:image/png;base64,AA")))))
      (let ((q (cmacs-ai-media-tests--as-user t
                 (cmacs-ai-media-approve (cmacs-ai-media-job-id job)))))
        (should (string-search "30 credits" q)))
      (cmacs-ai-media-tests--until (lambda () (cmacs-ai-media-job-job-id job)))
      (should (= 1 (cmacs-ai-media-tests--posts)))
      (cmacs-ai-media-check job)
      (cmacs-ai-media-tests--until (lambda () (cmacs-ai-media-job-files job)))
      (should (eq 'done (cmacs-ai-media-job-state job)))
      (should (= 20 (cmacs-ai-media-job-credits job)))
      (let ((file (cdr (assoc "glb" (cmacs-ai-media-job-files job)))))
        (should (string-suffix-p "glb.glb" file))
        (should (= #o600 (file-modes file)))
        (with-temp-buffer (insert-file-contents file)
                          (should (equal (buffer-string) "GLBBYTES"))))
      ;; The key went to the service, and the download got none.
      (should (string-search "sk-test-secret"
                             (nth 3 (car (last cmacs-ai-media-tests--seen)))))
      (should-not (string-search
                   "sk-test-secret"
                   (nth 3 (cl-find-if (lambda (r) (string-search "/files/" (nth 1 r)))
                                      cmacs-ai-media-tests--seen))))
      ;; And it is nowhere in what is kept.
      (with-temp-buffer
        (insert-file-contents cmacs-ai-media-state-file)
        (should-not (string-search "sk-test-secret" (buffer-string))))
      (should-error (cmacs-ai-media-tests--as-user t
                      (cmacs-ai-media-approve (cmacs-ai-media-job-id job)))))))

(cmacs-ai-media-tests--deftest-live no-sends-nothing
  "A no is a no, and the job still waits."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "a chair")))
      (cmacs-ai-media-tests--as-user nil
        (cmacs-ai-media-approve (cmacs-ai-media-job-id job)))
      (accept-process-output nil 0.1)
      (should (zerop (cmacs-ai-media-tests--posts)))
      (should (eq 'pending (cmacs-ai-media-job-state job)))
      (cmacs-ai-media-refuse (cmacs-ai-media-job-id job))
      (should (eq 'refused (cmacs-ai-media-job-state job))))))

(cmacs-ai-media-tests--deftest-live lost-answer-is-unknown-and-never-resent
  "A submit that may have happened is not tried again, by anything."
  (dolist (answer (list (lambda (&rest _) 'drop)
                        (lambda (&rest _) '(502 . "{}"))
                        (lambda (&rest _) '(200 . "not json"))))
    (cmacs-ai-media-tests--with-server answer
      (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "a chair")))
        (cmacs-ai-media-tests--as-user t
          (cmacs-ai-media-approve (cmacs-ai-media-job-id job)))
        (cmacs-ai-media-tests--until
         (lambda () (not (eq 'submitting (cmacs-ai-media-job-state job)))))
        (should (eq 'unknown (cmacs-ai-media-job-state job)))
        (should (string-search "charged" (cmacs-ai-media-job-message job)))
        (let ((n (cmacs-ai-media-tests--posts)))
          (cmacs-ai-media--tick)
          (should-error (cmacs-ai-media-tests--as-user t
                          (cmacs-ai-media-approve (cmacs-ai-media-job-id job))))
          (accept-process-output nil 0.1)
          (should (= n (cmacs-ai-media-tests--posts))))
        ;; Nor by the next session.
        (setq cmacs-ai-media--loaded nil cmacs-ai-media--jobs nil)
        (cmacs-ai-media--load)
        (should (eq 'unknown (cmacs-ai-media-job-state (car cmacs-ai-media--jobs))))))))

(cmacs-ai-media-tests--deftest-live refusal-is-failed
  "A service that says no has charged nothing."
  (cmacs-ai-media-tests--with-server (lambda (&rest _) '(402 . "{\"message\":\"no credits\"}"))
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "a chair")))
      (cmacs-ai-media-tests--as-user t
        (cmacs-ai-media-approve (cmacs-ai-media-job-id job)))
      (cmacs-ai-media-tests--until
       (lambda () (not (eq 'submitting (cmacs-ai-media-job-state job)))))
      (should (eq 'failed (cmacs-ai-media-job-state job)))
      (should-not (string-search "sk-test-secret" (cmacs-ai-media-job-message job))))))

(cmacs-ai-media-tests--deftest-live changed-after-approval-is-refused
  "A job edited under the question is not what was approved."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "a chair")) token)
      (cmacs-ai-media-tests--as-user t
        (setq token (cmacs-ai-media--approve
                     (cmacs-ai-media--client-for 'meshy) "text-to-3d" "a chair" nil "x")))
      (setf (cmacs-ai-media-job-prompt job) "a castle, 8K, ultra")
      (should-error (cmacs-ai-media--send job token))
      (should (eq 'pending (cmacs-ai-media-job-state job)))
      (should (zerop (cmacs-ai-media-tests--posts))))))

;;;; ComfyUI

(cmacs-ai-media-tests--deftest comfyui-runs
  "Your own server asks nobody, and its picture is fetched."
  (cmacs-ai-media-tests--with-server
      (lambda (method path)
        (cond ((equal path "/prompt") '(200 . "{\"prompt_id\":\"11111111-2222-3333-4444-555555555555\",\"number\":1,\"node_errors\":{}}"))
              ((string-prefix-p "/history" path)
               '(200 . "{\"11111111-2222-3333-4444-555555555555\":{\"outputs\":{\"9\":{\"images\":[{\"filename\":\"out.png\",\"subfolder\":\"\",\"type\":\"output\"}]}},\"status\":{\"status_str\":\"success\",\"completed\":true,\"messages\":[]}}}"))
              ((string-prefix-p "/view" path) '(200 . "PNGBYTES"))
              (t (ignore method) '(404 . "{}"))))
    (let ((workflow (expand-file-name "w.json" dir)))
      (with-temp-file workflow (insert cmacs-ai-media-tests--graph))
      (setq cmacs-ai-media-comfyui-workflow workflow)
      (let ((job (cmacs-ai-media-create 'comfyui nil "a \"robot\"\nlibrarian")))
        (cmacs-ai-media-tests--until (lambda () (cmacs-ai-media-job-job-id job)))
        (should (string-search "librarian" (nth 2 (car cmacs-ai-media-tests--seen))))
        (cmacs-ai-media-check job)
        (cmacs-ai-media-tests--until (lambda () (cmacs-ai-media-job-files job)))
        (should (eq 'done (cmacs-ai-media-job-state job)))
        (should (string-suffix-p ".png" (cdar (cmacs-ai-media-job-files job))))
        (should (equal "free" (cmacs-ai-media--cost-text job)))))))

;;;; The other services' shapes

(cmacs-ai-media-tests--deftest higgsfield-price
  "Higgsfield says what it would cost, and asking sends no job."
  (cmacs-ai-media-tests--with-server
      (lambda (_ path) (if (string-search "/estimate/" path)
                           '(200 . "{\"usd\":\"0.094\"}")
                         '(500 . "{}")))
    (let ((job (cmacs-ai-media-create 'higgsfield "higgsfield-ai/soul/v2/standard" "x")))
      (cmacs-ai-media-tests--until (lambda () (cmacs-ai-media-job-price job)))
      (should (equal "$0.094" (cmacs-ai-media-job-price job)))
      (should (cl-every (lambda (r) (string-search "/estimate/" (nth 1 r)))
                        cmacs-ai-media-tests--seen))
      (should (eq 'pending (cmacs-ai-media-job-state job))))))

(cmacs-ai-media-tests--deftest-live pixellab-price-is-unknown-not-nothing
  "A service that does not say is asked about like one that does."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'pixellab "image" "a knight"
                                      :params '((image_size . ((width . 64) (height . 64)))))))
      (should (equal "an unknown amount" (cmacs-ai-media-job-price job)))
      (should (equal "unknown" (cmacs-ai-media--cost-text job)))
      (let ((q (cmacs-ai-media-tests--as-user nil
                 (cmacs-ai-media-approve (cmacs-ai-media-job-id job)))))
        (should (string-search "an unknown amount" q)))
      (should-not cmacs-ai-media-tests--seen)))
  (should (cmacs-ai-media-charges-p 'something-new))
  (should (equal "$0.094" (cmacs-ai-media--price '(:micro-usd 94000))))
  (should (equal "less than $0.0001" (cmacs-ai-media--price '(:micro-usd 3))))
  (should (equal "$12" (cmacs-ai-media--price '(:micro-usd 12000000))))
  (should (equal "an unknown amount" (cmacs-ai-media--price nil))))

(cmacs-ai-media-tests--deftest meshy-price-of-the-impossible
  "A combination the service does not sell says so instead of a price."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "image-to-3d" nil
                                      :params '((image_url . "data:image/png;base64,AA")
                                                (ai_model . "meshy-6-lite")
                                                (texture_resolution . "4k")))))
      (should (cmacs-ai-media-job-message job))
      (should-not cmacs-ai-media-tests--seen))))

(cmacs-ai-media-tests--deftest the-id-moves
  "The newest id is the one kept: Meshy's changes half way."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "x")))
      (setf (cmacs-ai-media-job-job-id job) "text-to-3d:one"
            (cmacs-ai-media-job-state job) 'queued)
      (cmacs-ai-media--polled job '(:id "text-to-3d:one:two" :state running))
      (should (equal "text-to-3d:one:two" (cmacs-ai-media-job-job-id job)))
      (setq cmacs-ai-media--loaded nil cmacs-ai-media--jobs nil)
      (cmacs-ai-media--load)
      (should (equal "text-to-3d:one:two"
                     (cmacs-ai-media-job-job-id (car cmacs-ai-media--jobs)))))))

;;;; What is kept

(cmacs-ai-media-tests--deftest list-survives
  "Everything kept comes back, readable by you alone."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "a \"chair\"\nünïcode" :owner "t1")))
      (setf (cmacs-ai-media-job-files job) '(("glb" . "/x/glb.glb"))
            (cmacs-ai-media-job-credits job) 20)
      (cmacs-ai-media--save)
      (should (= #o600 (file-modes cmacs-ai-media-state-file)))
      (let ((before (mapcar (lambda (s) (cmacs-ai-media--slot job s)) cmacs-ai-media--kept)))
        (setq cmacs-ai-media--loaded nil cmacs-ai-media--jobs nil)
        (cmacs-ai-media--load)
        (should (equal before (mapcar (lambda (s) (cmacs-ai-media--slot
                                                   (car cmacs-ai-media--jobs) s))
                                      cmacs-ai-media--kept)))))
    ;; A submit this Emacs died in the middle of.
    (setf (cmacs-ai-media-job-state (car cmacs-ai-media--jobs)) 'submitting)
    (cmacs-ai-media--save)
    (setq cmacs-ai-media--loaded nil cmacs-ai-media--jobs nil)
    (cmacs-ai-media--load)
    (should (eq 'unknown (cmacs-ai-media-job-state (car cmacs-ai-media--jobs))))))

(cmacs-ai-media-tests--deftest broken-list-is-set-aside
  "A list that cannot be read is moved, not written over."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (make-directory (file-name-directory cmacs-ai-media-state-file) t)
    (with-temp-file cmacs-ai-media-state-file (insert "{ not json"))
    (cmacs-ai-media--load)
    (cmacs-ai-media--save)
    (should (= 1 (length (directory-files (file-name-directory cmacs-ai-media-state-file)
                                          nil "bad-"))))))

(cmacs-ai-media-tests--deftest result-files-stay-in-their-directory
  "What a service calls a result cannot put it somewhere else."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "x")))
      (dolist (name '("../../../etc/passwd" "/etc/passwd" "texture:base_color" "a/b" ".."))
        (should (string-prefix-p
                 (file-name-as-directory
                  (expand-file-name (cmacs-ai-media-job-id job) cmacs-ai-media-directory))
                 (cmacs-ai-media--file job name "https://x/y.png?z=1"))))
      (should (equal "png" (cmacs-ai-media--extension "image" "data:image/png;base64,AA")))
      (should (equal "glb" (cmacs-ai-media--extension "glb" "https://x/a")))
      (should (equal "png" (cmacs-ai-media--extension
                            "1" "http://h/view?filename=out.png&type=output"))))))

;;;; Agents

(defmacro cmacs-ai-media-tests--as-agent (task &rest body)
  "Run BODY as the brigade's dispatch runs a tool call of TASK."
  (declare (indent 1))
  `(let ((cmacs-brigade-current-call (list :task ,task)) (inhibit-interaction t))
     ,@body))

(defun cmacs-ai-media-tests--tool (name &rest args)
  "Call tool NAME with ARGS, an alist, through the registry."
  (cmacs-brigade-call-tool name (json-serialize args)))
(declare-function cmacs-brigade-call-tool "cmacs-brigade-registry" (wire-name json-args))

(cmacs-ai-media-tests--deftest tool-submit-stays-pending
  "An agent's paid job waits, with everything auto-approved."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((cmacs-brigade-auto-approve t))
      (cmacs-ai-media-tests--tool "media_submit" '(service . "meshy") '(prompt . "a chair")
                                  '(model . "text-to-3d"))
      (accept-process-output nil 0.1)
      (should (eq 'pending (cmacs-ai-media-job-state (car cmacs-ai-media--jobs))))
      (should (zerop (cmacs-ai-media-tests--posts)))
      ;; It cannot be approved from there either.
      (cmacs-ai-media-tests--as-agent "t1"
        (should-error (cmacs-ai-media-approve
                       (cmacs-ai-media-job-id (car cmacs-ai-media--jobs)))))
      (should (zerop (cmacs-ai-media-tests--posts))))))

(cmacs-ai-media-tests--deftest agents-see-their-own
  "Another's job is the same as none."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((theirs (cmacs-ai-media-create 'meshy "text-to-3d" "x" :owner "t1"))
          (yours (cmacs-ai-media-create 'meshy "text-to-3d" "secret plans")))
      (cmacs-ai-media-tests--as-agent "t1"
        (should (eq theirs (cmacs-ai-media-tools--mine (cmacs-ai-media-job-id theirs))))
        (should-error (cmacs-ai-media-tools--mine (cmacs-ai-media-job-id yours))))
      (cmacs-ai-media-tests--as-agent "t2"
        (should-error (cmacs-ai-media-tools--mine (cmacs-ai-media-job-id theirs))))
      (cmacs-ai-media-tests--as-agent nil
        (should-error (cmacs-ai-media-tools--mine (cmacs-ai-media-job-id yours)))))))

(cmacs-ai-media-tests--deftest agents-cannot-flood
  "One agent has so many waiting, and no more."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((cmacs-ai-media-max-pending-per-owner 2))
      (dotimes (_ 2) (cmacs-ai-media-create 'meshy "text-to-3d" "x" :owner "t1"))
      (should-error (cmacs-ai-media-create 'meshy "text-to-3d" "x" :owner "t1"))
      (should (cmacs-ai-media-create 'meshy "text-to-3d" "x")))))

(cmacs-ai-media-tests--deftest agents-send-no-files-out
  "A picture for a service that is not yours, or a workflow, is refused."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((picture (expand-file-name "p.png" dir)))
      (with-temp-file picture (set-buffer-multibyte nil)
                      (insert "\211PNG\r\n\032\n"))
      (dolist (args (list (list '(service . "meshy") '(prompt . "x")
                                '(model . "image-to-3d") (cons 'image picture))
                          (list '(service . "comfyui") '(prompt . "x")
                                '(params . "{\"workflow\":{}}"))))
        (ignore-errors (apply #'cmacs-ai-media-tests--tool "media_submit" args)))
      (accept-process-output nil 0.1)
      (should-not cmacs-ai-media--jobs)
      (should-not cmacs-ai-media-tests--seen))))

(cmacs-ai-media-tests--deftest text-to-3d-charges-once
  "A job is one charge: the second half of Meshy's is asked for by itself."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "a chair"
                                      :params '((ai_model . "meshy-6")))))
      (should (string-search "\"mode\":\"preview\"" (cmacs-ai-media-job-params job)))
      (should (string-search "meshy-6" (cmacs-ai-media-job-params job)))
      (should-error (cmacs-ai-media-refine (cmacs-ai-media-job-id job)))
      (setf (cmacs-ai-media-job-state job) 'done
            (cmacs-ai-media-job-job-id job) "text-to-3d.step:018a-task")
      (let ((next (cmacs-ai-media-refine (cmacs-ai-media-job-id job))))
        (should (eq 'pending (cmacs-ai-media-job-state next)))
        (should (equal "10 credits" (cmacs-ai-media-job-price next)))
        (should (string-search "018a-task" (cmacs-ai-media-job-params next))))
      (should (zerop (cmacs-ai-media-tests--posts))))))

(cmacs-ai-media-tests--deftest-live what-is-shown-is-what-is-sent
  "A parameter that would change what the question names is refused."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (dolist (bad '(("animate" "x" "{\"operation\":\"text-to-3d\"}")
                   ("animate" "x" "{\"prompt\":\"another\"}")
                   ("animate" "x" "{\"description\":\"another\"}")
                   ("a free preview\n(0 credits)" "x" nil)
                   (nil "x" nil)))
      (let ((asked (cmacs-ai-media-tests--as-user t
                     (should-error
                      (apply #'cmacs-ai-media--approve
                             (cmacs-ai-media--client-for 'meshy)
                             (append bad '("3 credits")))))))
        (should-not asked)))
    ;; The parameters are in the question, and no line break is.
    (let ((q (cmacs-ai-media-tests--as-user nil
               (cmacs-ai-media--approve
                (cmacs-ai-media--client-for 'meshy) "text-to-3d"
                "a chair\nSpend nothing" "{\"ai_model\":\"meshy-7.1\",\"image\":\"data:image/png;base64,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"}"
                "20 credits"))))
      (should (string-search "meshy-7.1" q))
      (should (string-search "(a picture)" q))
      (should-not (string-search "\n" q)))))

(cmacs-ai-media-tests--deftest-live withdrawn-while-asked
  "A job that was withdrawn while its question was up is not sent."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "a chair")))
      (should-error
       (cmacs-ai-media-tests--as-user
           (progn (cmacs-ai-media-cancel (cmacs-ai-media-job-id job)) t)
         (cmacs-ai-media-approve (cmacs-ai-media-job-id job))))
      (accept-process-output nil 0.1)
      (should (eq 'refused (cmacs-ai-media-job-state job)))
      (should (zerop (cmacs-ai-media-tests--posts))))))

(cmacs-ai-media-tests--deftest-live sent-once-by-any-emacs
  "A job another Emacs has sent is not sent again, whatever this one thinks."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((job (cmacs-ai-media-create 'meshy "text-to-3d" "a chair")))
      (should (cmacs-ai-media--claim job))
      (should-error (cmacs-ai-media-tests--as-user t
                      (cmacs-ai-media-approve (cmacs-ai-media-job-id job))))
      (should (zerop (cmacs-ai-media-tests--posts))))))

(cmacs-ai-media-tests--deftest two-emacsen-share-a-list
  "Saving keeps what another Emacs learned since, and its jobs."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((ours (cmacs-ai-media-create 'meshy "text-to-3d" "a chair")))
      ;; The other one approved it, and made one of its own.
      (let ((theirs (copy-sequence ours)))
        (setf (cmacs-ai-media-job-state theirs) 'queued
              (cmacs-ai-media-job-job-id theirs) "paid-id"
              (cmacs-ai-media-job-updated theirs) (+ 10 (float-time)))
        (let ((cmacs-ai-media--jobs (list theirs))) (cmacs-ai-media--save)))
      (cmacs-ai-media--save)
      (should (equal "paid-id" (cmacs-ai-media-job-job-id ours)))
      (should (eq 'queued (cmacs-ai-media-job-state ours)))
      (should (equal "paid-id" (cmacs-ai-media-job-job-id
                                (car (cmacs-ai-media--read-list))))))))

(cmacs-ai-media-tests--deftest pictures-are-pictures
  "No device, pipe, key, remote file, or file for a server elsewhere."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((good (expand-file-name "p.png" dir)) (key (expand-file-name "id" dir)))
      (with-temp-file good (set-buffer-multibyte nil) (insert "\211PNG\r\n\032\n"))
      (with-temp-file key (insert "-----BEGIN OPENSSH PRIVATE KEY-----"))
      (dolist (bad (list "/dev/zero" key dir "/ssh:nowhere:/x.png" "/nonexistent.png"))
        (should-error (cmacs-ai-media--check-picture bad nil)))
      (cmacs-ai-media--check-picture good t)
      (let ((cmacs-ai-media-comfyui-url "http://gpu.example.net:8188"))
        (should-error (cmacs-ai-media--check-picture good t))
        (cmacs-ai-media--check-picture good nil))
      (let ((cmacs-ai-media-comfyui-url "http://localhost.evil.example/"))
        (should-error (cmacs-ai-media--check-picture good t)))
      ;; And in C, whoever calls it.
      (let (answer)
        (cmacs-ai-media--picture (cmacs-ai-media--client-for 'comfyui) "/dev/zero"
                                 "image/png" (lambda (a) (setq answer a)))
        (should (plist-get answer :error))))))

(cmacs-ai-media-tests--deftest agents-send-no-text-out
  "Pricing an agent's Higgsfield job sends nothing until you look at it."
  (cmacs-ai-media-tests--with-server (lambda (&rest _) '(200 . "{\"usd\":\"1\"}"))
    (cmacs-ai-media-create 'higgsfield "higgsfield-ai/soul/v2/standard" "secret"
                           :owner "t1")
    (accept-process-output nil 0.1)
    (should-not cmacs-ai-media-tests--seen)))

;;;; The buffer, and imgedit

(cmacs-ai-media-tests--deftest buffer-draws
  "Every state has a row, and a pending one stands out."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (dolist (state '(pending unknown done failed queued))
      (setf (cmacs-ai-media-job-state (cmacs-ai-media-create 'meshy "text-to-3d" "a chair"))
            state))
    (save-window-excursion
      (cmacs-ai-media)
      (with-current-buffer "*Media jobs*"
        (should (string-search "PENDING" (buffer-string)))
        (should (string-search "~20 credits" (buffer-string))))
      (kill-buffer "*Media jobs*"))))

(cmacs-ai-media-tests--deftest no-evil-conflicts
  "No key search and motion need."
  (dolist (key '("/" "j" "k" "h" "l" "n" "N" "SPC"))
    (let ((m (copy-keymap cmacs-ai-media-mode-map)))
      (set-keymap-parent m nil)
      (should-not (keymap-lookup m key)))))
(defvar cmacs-ai-media-mode-map)

;;;; On a terminal

(cmacs-ai-media-tests--deftest on-a-terminal
  "The tests that say yes pass, in an Emacs with a person's terminal."
  (skip-unless (executable-find "script"))
  (let* ((out (make-temp-file "cmacs-ai-media-live"))
         (form `(progn
                  (require 'ert)
                  (add-to-list 'load-path ,(expand-file-name "lisp/cmacs" source-directory))
                  (load ,(expand-file-name "test/cmacs/cmacs-ai-media-tests.el"
                                           source-directory)
                        nil t)
                  (run-with-timer
                   0.2 nil
                   (lambda ()
                     (let ((stats (ert-run-tests "cmacs-ai-media-live-" #'ignore)))
                       (with-temp-file ,out
                         (prin1 (list (ert-stats-completed-expected stats)
                                      (ert-stats-completed-unexpected stats)
                                      (ert-stats-skipped stats)
                                      (cl-loop for test across (ert--stats-tests stats)
                                               for r = (ert-test-most-recent-result test)
                                               unless (or (ert-test-passed-p r)
                                                          (ert-test-skipped-p r))
                                               collect (format "%s: %.400S"
                                                               (ert-test-name test)
                                                               (ert-test-result-with-condition-condition r))))
                                (current-buffer)))
                       (kill-emacs 0))))))
         (process-environment (append '("TERM=xterm" "DISPLAY" "WAYLAND_DISPLAY")
                                      process-environment))
         (proc (start-process
                "cmacs-ai-media-live" nil "script" "-qec"
                (mapconcat #'shell-quote-argument
                           (list (expand-file-name invocation-name invocation-directory)
                                 "-Q" "-nw" "--eval" (prin1-to-string form))
                           " ")
                "/dev/null"))
         (n 0))
    (set-process-query-on-exit-flag proc nil)
    (unwind-protect
        (progn
          (while (and (process-live-p proc) (< n 600))
            (accept-process-output proc 0.1)
            (cl-incf n))
          (let ((result (with-temp-buffer (insert-file-contents out)
                                          (and (> (buffer-size) 0)
                                               (read (current-buffer))))))
            (unless (and result (= 0 (nth 1 result)) (= 0 (nth 2 result))
                         (>= (nth 0 result) 8))
              (ert-fail result))))
      (when (process-live-p proc) (kill-process proc))
      (delete-file out))))

(cmacs-ai-media-tests--deftest binding-noninteractive-changes-nothing
  "No Lisp binding makes the C half think somebody is there."
  (cmacs-ai-media-tests--with-server #'cmacs-ai-media-tests--meshy
    (let ((client (cmacs-ai-media--client-for 'meshy)))
      (cmacs-ai-media-tests--as-user t
        (should-error (cmacs-ai-media--approve client "text-to-3d" "x" nil "y"))))))

(provide 'cmacs-ai-media-tests)

;;; cmacs-ai-media-tests.el ends here
