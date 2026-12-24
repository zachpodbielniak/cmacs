;;; cmacs-mcp-tests.el --- Tests for the MCP server  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The listening socket is a real file in $XDG_RUNTIME_DIR, and for a
;; long time nothing removed it: stopping the server closed the listener
;; and left the inode, so a machine collected one dead
;; cmacs-mcp-<pid>.sock per session ever run.  One real directory had 97.
;;
;; There are three ways they are left behind and three ways they are
;; cleaned, so all three are tested: a clean stop, an exit that never
;; stopped, and a crash that reached neither.

;;; Code:

(require 'ert)

(defconst cmacs-mcp-tests--root
  (expand-file-name "../.." (file-name-directory
                             (or load-file-name buffer-file-name)))
  "Repository root, captured at load: `load-file-name' is nil by the
time a test body runs.")

(defun cmacs-mcp-tests--available-p ()
  (and (fboundp 'cmacs-mcp-start) (fboundp 'cmacs-mcp-socket-path)))

(defun cmacs-mcp-tests--socket-dir ()
  "The directory this build's server actually puts its socket in.

Asked of the server rather than guessed: with no XDG_RUNTIME_DIR, GLib
falls back to the cache directory, and a path too long for sun_path
moves to $TMPDIR/cmacs-UID -- neither of which is `temporary-file-directory'."
  (cmacs-mcp-start)
  (unwind-protect (file-name-directory (cmacs-mcp-socket-path))
    (cmacs-mcp-stop)))

(ert-deftest cmacs-mcp-stop-removes-its-socket ()
  "A clean stop takes the file with it, not just the listener."
  (skip-unless (cmacs-mcp-tests--available-p))
  (cmacs-mcp-start)
  (unwind-protect
      (let ((path (cmacs-mcp-socket-path)))
        (should (stringp path))
        (should (file-exists-p path))
        (cmacs-mcp-stop)
        (should-not (file-exists-p path)))
    (ignore-errors (cmacs-mcp-stop))))

(ert-deftest cmacs-mcp-restart-reuses-a-clean-path ()
  "Starting again after a stop works, and leaves one socket behind it."
  (skip-unless (cmacs-mcp-tests--available-p))
  (cmacs-mcp-start)
  (let ((first (cmacs-mcp-socket-path)))
    (cmacs-mcp-stop)
    (cmacs-mcp-start)
    (let ((second (cmacs-mcp-socket-path)))
      ;; same pid, so the same path -- which is exactly the case that
      ;; fails if the previous inode was left lying around
      (should (equal first second))
      (should (file-exists-p second))
      (cmacs-mcp-stop)
      (should-not (file-exists-p second)))))

(ert-deftest cmacs-mcp-start-sweeps-sockets-of-dead-processes ()
  "A start clears sockets whose owning process is gone.

The crash path reaches neither the stop nor the atexit handler, so the
sweep is the only thing that ever removes those -- and the only thing
that clears a machine which has already accumulated them."
  (skip-unless (cmacs-mcp-tests--available-p))
  (let* ((dir (cmacs-mcp-tests--socket-dir))
         ;; A pid that cannot be running: above the system maximum.
         (dead (expand-file-name "cmacs-mcp-4194303.sock" dir))
         ;; Not ours to remove: right prefix, wrong shape.
         (decoy (expand-file-name "cmacs-mcp-notapid.sock" dir))
         (unrelated (expand-file-name "cmacs-mcp-4194303.sock.bak" dir)))
    (unwind-protect
        (progn
          (dolist (f (list dead decoy unrelated))
            (with-temp-file f (insert "")))
          (cmacs-mcp-start)
          (should-not (file-exists-p dead))
          ;; only the exact cmacs-mcp-<digits>.sock shape is swept
          (should (file-exists-p decoy))
          (should (file-exists-p unrelated))
          ;; and the live one it just made is untouched
          (should (file-exists-p (cmacs-mcp-socket-path)))
          (cmacs-mcp-stop))
      (ignore-errors (cmacs-mcp-stop))
      (dolist (f (list dead decoy unrelated))
        (ignore-errors (delete-file f))))))

(ert-deftest cmacs-mcp-sweep-keeps-a-live-instance ()
  "Another running cmacs is a normal thing to find, and is left alone."
  (skip-unless (cmacs-mcp-tests--available-p))
  (let* ((dir (cmacs-mcp-tests--socket-dir))
         ;; This process is certainly alive.
         (live (expand-file-name (format "cmacs-mcp-%d.sock.keep" (emacs-pid))
                                 dir))
         (other (expand-file-name "cmacs-mcp-1.sock" dir)))
    (unwind-protect
        (progn
          (with-temp-file live (insert ""))
          ;; pid 1 is init: alive on any system this runs on
          (with-temp-file other (insert ""))
          (cmacs-mcp-start)
          (should (file-exists-p other))
          (cmacs-mcp-stop))
      (ignore-errors (cmacs-mcp-stop))
      (dolist (f (list live other))
        (ignore-errors (delete-file f))))))


;;;; Missing tool arguments

(ert-deftest cmacs-mcp-missing-argument-is-an-error-not-a-critical ()
  "A tool called without a required argument answers, quietly.

Arguments come from a model, so a missing one is ordinary input, not a
programming error.  `json_object_get_string_member' asserts when the
member is absent -- it still returns NULL, so the handlers behaved
correctly, but every such call logged a Json-CRITICAL, which is fatal
under G_DEBUG=fatal-criticals.  The handlers now use the with-default
form, which returns NULL for an absent *or* null member without
complaining."
  (skip-unless (cmacs-mcp-tests--available-p))
  (let ((file (expand-file-name "cmacs/mcp" cmacs-mcp-tests--root)))
    (skip-unless (file-directory-p file))
    ;; Asserted against the sources: the criticals happen in a live
    ;; session against a running server, which ERT cannot observe.
    (let ((offenders nil))
      (dolist (f (directory-files file t "\\.c\\'"))
        (with-temp-buffer
          (insert-file-contents f)
          (goto-char (point-min))
          (while (re-search-forward
                  "json_object_get_string_member ([^)]*\"" nil t)
            ;; A literal key with no has_member guard on the same line is
            ;; the shape that logs.
            (let ((line (buffer-substring (line-beginning-position)
                                          (line-end-position))))
              (unless (string-match-p "has_member" line)
                (push (format "%s: %s" (file-name-nondirectory f)
                              (string-trim line))
                      offenders))))))
      (should (equal nil offenders)))))

;;;; Client strings are data

(defun cmacs-mcp-tests--exchange (requests)
  "Send REQUESTS, (METHOD . PARAMS) conses, to a real server.
Return their results in order, as alists; an error reply as (error ...)."
  (let ((out "") (id 1) (path nil) (proc nil))
    (cmacs-mcp-start)
    (setq path (cmacs-mcp-socket-path))
    (unwind-protect
        (progn
          (setq proc (make-network-process
                      :name "mcp-test" :family 'local :service path
                      :noquery t :coding 'utf-8-unix
                      :filter (lambda (_p s) (setq out (concat out s)))))
          (process-send-string
           proc
           (concat
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\","
            "\"params\":{\"protocolVersion\":\"2024-11-05\","
            "\"capabilities\":{},\"clientInfo\":{\"name\":\"ert\","
            "\"version\":\"0\"}}}\n"
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n"
            (mapconcat
             (lambda (r)
               (concat (json-serialize
                        `((jsonrpc . "2.0") (id . ,(setq id (1+ id)))
                          (method . ,(car r)) (params . ,(cdr r))))
                       "\n"))
             requests "")))
          (let* ((deadline (+ (float-time) 30))
                 (replies
                  (lambda ()
                    (delq nil
                          (mapcar (lambda (line)
                                    (ignore-errors
                                      (json-parse-string
                                       line :object-type 'alist
                                       :array-type 'list)))
                                  (split-string out "\n" t)))))
                 (find (lambda (n)
                         (seq-find (lambda (r) (equal n (alist-get 'id r)))
                                   (funcall replies)))))
            (while (and (< (float-time) deadline)
                        (not (seq-every-p find (number-sequence 2 id))))
              (accept-process-output proc 0.1))
            (mapcar (lambda (n)
                      (let ((r (funcall find n)))
                        (should r)
                        (or (alist-get 'result r) r)))
                    (number-sequence 2 id))))
      (ignore-errors (delete-process proc))
      (ignore-errors (cmacs-mcp-stop)))))

(defun cmacs-mcp-tests--call (tool args)
  "The tools/call request for TOOL with ARGS, an alist."
  `("tools/call" (name . ,tool)
    (arguments . ,(or args (make-hash-table)))))

(defun cmacs-mcp-tests--prompt (prompt args)
  "The prompts/get request for PROMPT with ARGS, an alist."
  `("prompts/get" (name . ,prompt)
    (arguments . ,(or args (make-hash-table)))))

(defun cmacs-mcp-tests--content (result)
  "The first content item of a tools/call RESULT."
  (car (alist-get 'content result)))

(defun cmacs-mcp-tests--prompt-text (result)
  "All the text of a prompts/get RESULT."
  (mapconcat (lambda (m)
               (mapconcat (lambda (item) (or (alist-get 'text item) ""))
                          (alist-get 'content m) "\n"))
             (alist-get 'messages result) "\n"))

(defvar cmacs-mcp-tests--pwned nil "Set by a string that was evaluated.")

(ert-deftest cmacs-mcp-c-list-evaluates-nothing-it-is-sent ()
  "cmacs.c.list takes a known kind and a glob, and runs neither."
  (skip-unless (cmacs-mcp-tests--available-p))
  (skip-unless (fboundp 'cmacs-c-list-defuns))
  (setq cmacs-mcp-tests--pwned nil)
  (let* ((set "(setq cmacs-mcp-tests--pwned t)")
         (r (cmacs-mcp-tests--exchange
             (list
              (cmacs-mcp-tests--call
               "cmacs.c.list" `((kind . ,(format "defuns nil) %s (list" set))))
              (cmacs-mcp-tests--call
               "cmacs.c.list" `((kind . "defun")
                                (glob . ,(format "x\") %s (list \"" set))))
              (cmacs-mcp-tests--call
               "cmacs.c.list" '((kind . "defun") (glob . "car") (limit . 5)))
              (cmacs-mcp-tests--call
               "cmacs.c.defun_info"
               `((name . ,(format "car\") %s (list \"" set))))))))
    (should-not cmacs-mcp-tests--pwned)
    (should (eq t (alist-get 'isError (nth 0 r))))
    (should (string-match-p "unknown kind"
                            (alist-get 'text (cmacs-mcp-tests--content
                                              (nth 0 r)))))
    ;; An ordinary call still answers.
    (should-not (eq t (alist-get 'isError (nth 2 r))))
    (should (string-match-p "car" (alist-get 'text (cmacs-mcp-tests--content
                                                    (nth 2 r)))))))

(ert-deftest cmacs-mcp-prompts-evaluate-nothing-and-withhold ()
  "A prompt's `buffer' is a name, under the rules of buffer://."
  (skip-unless (cmacs-mcp-tests--available-p))
  (skip-unless (require 'cmacs-redact nil t))
  (setq cmacs-mcp-tests--pwned nil)
  (let ((open (get-buffer-create "mcp \"open\" \\ buf"))
        (hidden (get-buffer-create "mcp-hidden-buf"))
        ;; Made here: the backtrace in the prompt quotes this test, so a
        ;; text spelled out in it would be found either way.
        (secret (format "hidden-%s" (emacs-pid)))
        (evil "x\")) (setq cmacs-mcp-tests--pwned t) ((\""))
    (unwind-protect
        (progn
          (with-current-buffer open (insert "open text"))
          (with-current-buffer hidden (insert secret))
          (cl-letf (((symbol-function 'cmacs-redact-resource-guard)
                     (lambda (kind &optional name &rest _)
                       (when (and (equal kind "buffer")
                                  (equal name "mcp-hidden-buf"))
                         (error "No such buffer")))))
            (let ((r (with-current-buffer open
                       (cmacs-mcp-tests--exchange
                        (append
                         (mapcan
                          (lambda (prompt)
                            (mapcar (lambda (b)
                                      (cmacs-mcp-tests--prompt
                                       prompt `((buffer . ,b))))
                                    (list evil (buffer-name open)
                                          (buffer-name hidden))))
                          '("debug_session" "code_review"))
                         ;; `buffer' is optional: the current one.
                         (list (cmacs-mcp-tests--prompt "code_review" nil)))))))
              (should-not cmacs-mcp-tests--pwned)
              (dolist (n '(1 4))
                (should (string-match-p
                         "open text"
                         (cmacs-mcp-tests--prompt-text (nth n r)))))
              (dolist (n '(2 5))
                (should-not (string-match-p
                             (regexp-quote secret)
                             (format "%S" (nth n r)))))
              (should (alist-get 'messages (nth 6 r))))))
      (kill-buffer open)
      (kill-buffer hidden))))

(ert-deftest cmacs-mcp-snapshot-answers-with-an-image ()
  "cad_snapshot returns the PNG it made.

It, and lrgterm_dump_screen, which needs an lrg frame to test, compared the printed form of the Lisp result, quotes and all, with
what they expected, so neither ever got as far as reading the file."
  (skip-unless (cmacs-mcp-tests--available-p))
  (skip-unless (fboundp 'cmacs-cad-assembly-names))
  ;; Before the stub: the tool's own `require' would undo it.
  (skip-unless (require 'cmacs-cad-mcp nil t))
  (let ((png (make-temp-file "mcp-snap" nil ".png"))
        (bytes (unibyte-string #x89 ?P ?N ?G 13 10 26 10 1 2 3)))
    (unwind-protect
        (let ((coding-system-for-write 'binary))
          (write-region bytes nil png nil 'silent)
          (cl-letf (((symbol-function 'cmacs-cad-mcp-snapshot)
                     (lambda (&rest _) png)))
            (let ((c (cmacs-mcp-tests--content
                      (car (cmacs-mcp-tests--exchange
                            (list (cmacs-mcp-tests--call
                                   "cad_snapshot" nil)))))))
              (should (equal "image" (alist-get 'type c)))
              (should (equal bytes (base64-decode-string
                                    (alist-get 'data c)))))))
      (ignore-errors (delete-file png)))))

(provide 'cmacs-mcp-tests)

;;; cmacs-mcp-tests.el ends here
