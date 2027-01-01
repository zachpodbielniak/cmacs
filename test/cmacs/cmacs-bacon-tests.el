;;; cmacs-bacon-tests.el --- Tests for bacon shell integration -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for the CMacs bacon shell integration.
;; Tests cover shell start/stop lifecycle, command evaluation,
;; C block evaluation, alias get/set, completion, environment,
;; file sourcing, and running state predicates.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)

(defvar bacon-buffer-name)
(declare-function bacon "cmacs-bacon" ())

(declare-function cmacs-feature-p "cmacs-glib-tests")

;;; Start/stop lifecycle tests

(ert-deftest cmacs-bacon-test-start ()
  "Test that `bacon-start' returns non-nil."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (should (bacon-start))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-start-idempotent ()
  "Test that starting an already-running shell returns non-nil without error."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (should (bacon-start)))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-stop-returns-nil ()
  "Test that `bacon-stop' returns nil."
  (skip-unless (cmacs-feature-p 'bacon))
  (bacon-start)
  (should-not (bacon-stop)))

(ert-deftest cmacs-bacon-test-stop-when-not-running ()
  "Test that stopping when not running is a no-op."
  (skip-unless (cmacs-feature-p 'bacon))
  ;; Ensure stopped state.
  (bacon-stop)
  (should-not (bacon-stop)))

;;; Running predicate tests

(ert-deftest cmacs-bacon-test-running-p-after-start ()
  "Test that `bacon-running-p' is non-nil after start."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (should (bacon-running-p)))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-running-p-after-stop ()
  "Test that `bacon-running-p' is nil after stop."
  (skip-unless (cmacs-feature-p 'bacon))
  (bacon-start)
  (bacon-stop)
  (should-not (bacon-running-p)))

(ert-deftest cmacs-bacon-test-running-p-initial ()
  "Test that `bacon-running-p' returns t or nil."
  (skip-unless (cmacs-feature-p 'bacon))
  (let ((result (bacon-running-p)))
    (should (memq result '(t nil)))))

;;; Eval tests

(ert-deftest cmacs-bacon-test-eval-returns-exit-and-output ()
  "Test that `bacon-eval' returns a cons (EXIT-CODE . OUTPUT)."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (let ((rc (bacon-eval "true")))
          (should (consp rc))
          (should (integerp (car rc)))
          (should (= (car rc) 0))
          (should (stringp (cdr rc)))))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-eval-false ()
  "Test that `bacon-eval' of false reports a nonzero exit code."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (let ((rc (bacon-eval "false")))
          (should (consp rc))
          (should (integerp (car rc)))
          (should (/= (car rc) 0))))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-eval-requires-string ()
  "Test that `bacon-eval' rejects non-string command."
  (skip-unless (cmacs-feature-p 'bacon))
  (should-error (bacon-eval 42)
                :type 'wrong-type-argument))

(ert-deftest cmacs-bacon-test-eval-auto-starts ()
  "Test that `bacon-eval' auto-starts the shell if not running."
  (skip-unless (cmacs-feature-p 'bacon))
  ;; Ensure stopped.
  (bacon-stop)
  (unwind-protect
      (progn
        (bacon-eval "true")
        (should (bacon-running-p)))
    (bacon-stop)))

;;; C block eval tests

(ert-deftest cmacs-bacon-test-eval-c-returns-exit-and-output ()
  "Test that `bacon-eval-c' returns a cons (EXIT-CODE . OUTPUT)."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (let ((rc (bacon-eval-c "int main(void) { return 0; }")))
          (should (consp rc))
          (should (integerp (car rc)))
          (should (stringp (cdr rc)))))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-eval-c-requires-string ()
  "Test that `bacon-eval-c' rejects non-string code."
  (skip-unless (cmacs-feature-p 'bacon))
  (should-error (bacon-eval-c 42)
                :type 'wrong-type-argument))

;;; Alias tests

(ert-deftest cmacs-bacon-test-alias-set-and-get ()
  "Test setting and retrieving a bacon alias."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (bacon-alias "test-alias" "echo hello")
        (let ((val (bacon-alias "test-alias")))
          (should (equal val "echo hello"))))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-alias-get-nonexistent ()
  "Test that getting a nonexistent alias returns nil."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (should-not (bacon-alias "nonexistent-alias-xyz-12345")))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-alias-requires-string-name ()
  "Test that `bacon-alias' requires a string name."
  (skip-unless (cmacs-feature-p 'bacon))
  (should-error (bacon-alias 42)
                :type 'wrong-type-argument))

;;; Completion tests

(ert-deftest cmacs-bacon-test-complete-returns-list ()
  "Test that `bacon-complete' returns a list."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (let ((result (bacon-complete "ech")))
          (should (listp result))))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-complete-requires-string ()
  "Test that `bacon-complete' requires a string prefix."
  (skip-unless (cmacs-feature-p 'bacon))
  (should-error (bacon-complete 42)
                :type 'wrong-type-argument))

(ert-deftest cmacs-bacon-test-complete-no-shell ()
  "Test that `bacon-complete' returns nil when shell is not running."
  (skip-unless (cmacs-feature-p 'bacon))
  (bacon-stop)
  (should-not (bacon-complete "anything")))

;;; Environment tests

(ert-deftest cmacs-bacon-test-environment-returns-list ()
  "Test that `bacon-environment' returns a list."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (bacon-eval "true")
        (let ((env (bacon-environment)))
          (should (listp env))))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-environment-no-shell ()
  "Test that `bacon-environment' returns nil when shell is not running."
  (skip-unless (cmacs-feature-p 'bacon))
  (bacon-stop)
  (should-not (bacon-environment)))

;;; Source tests

(ert-deftest cmacs-bacon-test-source-requires-string ()
  "Test that `bacon-source' requires a string file path."
  (skip-unless (cmacs-feature-p 'bacon))
  (should-error (bacon-source 42)
                :type 'wrong-type-argument))

(ert-deftest cmacs-bacon-test-source-nonexistent-file ()
  "Test that `bacon-source' signals bacon-error for missing file."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (should-error (bacon-source "/nonexistent/path/to/file.sh")
                      :type 'bacon-error))
    (bacon-stop)))

(defun cmacs-bacon-tests--in-child (form)
  "The output of FORM in a new batch Emacs, which must exit 0."
  (with-temp-buffer
    (let ((status (call-process
                   (expand-file-name invocation-name invocation-directory)
                   nil t nil "--batch" "-Q" "--eval" (prin1-to-string form))))
      (ert-info ((buffer-string) :prefix "child: ")
        (should (equal status 0)))
      (buffer-string))))

(ert-deftest cmacs-bacon-test-shell-cannot-take-the-editor-with-it ()
  "`exec', `trap' and `kill $$' in the in-process shell are refused.
There the shell's process is Emacs, under --gowl the desktop session.
In a child, since each of these used to end or damage it."
  (skip-unless (cmacs-feature-p 'bacon))
  (let* ((home (make-temp-file "bacon-home" t))
         (process-environment (cons (concat "HOME=" home)
                                    process-environment))
         (out nil))
    (unwind-protect
        (progn
          ;; The first eval sources this; what follows an exec never ran.
          (with-temp-file (expand-file-name ".baconrc" home)
            (insert "exec true\n"))
          (setq out
                (cmacs-bacon-tests--in-child
                 '(progn
                    (dolist (line '("exec true" "builtin exec true"
                                    "command exec true" "eval 'exec true'"
                                    "trap 'echo x' INT" "trap '' TERM"
                                    "trap - CHLD" "kill $$" "kill -9 $$"
                                    "exec false; echo after"))
                      (princ (format "%s => %S\n" line (bacon-eval line))))
                    ;; Still the shell's own business.
                    (dolist (line '("trap 'echo bye' EXIT" "trap -p"
                                    "exec" "(exec echo sub)"
                                    "sleep 9 & kill %1"))
                      (princ (format "%s => %S\n" line (bacon-eval line))))
                    ;; An exit or a refused exec is not for ever.
                    (bacon-eval "exit 3")
                    (princ (format "%S\n" (bacon-eval "echo alive"))))))
          (dolist (line '("exec true" "builtin exec true"
                          "command exec true" "eval 'exec true'"
                          "trap 'echo x' INT" "trap '' TERM"
                          "trap - CHLD" "kill $$" "kill -9 $$"))
            (should (string-match-p
                     (concat "^" (regexp-quote line)
                             " => ([1-9][0-9]* \\. \"[^\"]*refused")
                     out)))
          (should-not (string-match-p "after\n" out))
          (should (string-match-p "^trap 'echo bye' EXIT => (0" out))
          (should (string-match-p "^exec => (0" out))
          (should (string-match-p "(exec echo sub) => (0 \\. \"sub" out))
          (should (string-match-p "%1 => (0" out))
          (should (string-match-p "(0 \\. \"alive\n\")" out)))
      (delete-directory home t))))

(ert-deftest cmacs-bacon-test-killed-job-is-not-an-editor ()
  "A job killed as it starts ends, and never shuts Emacs down in a copy.
The copy had Emacs's signal handlers until the shell in it let go of
them; a signal in between hung it for good, with our descriptors."
  (skip-unless (cmacs-feature-p 'bacon))
  (skip-unless (file-directory-p "/proc"))
  (let* ((mark (format "bacon-copy-%d-%d" (emacs-pid) (random 1000000)))
         (out (cmacs-bacon-tests--in-child
               `(progn
                  (ignore ,mark)
                  (bacon-start)
                  (dotimes (_ 150) (bacon-eval "sleep 9 & kill %1"))
                  (sleep-for 0.3)
                  ;; What is left of this command line, but for this one.
                  (let ((left 0))
                    (dolist (pid (directory-files "/proc" nil "\\`[0-9]+\\'"))
                      (unless (= (string-to-number pid) (emacs-pid))
                        (with-temp-buffer
                          (ignore-errors
                            (insert-file-contents-literally
                             (format "/proc/%s/cmdline" pid)))
                          (when (search-forward ,mark nil t)
                            (setq left (1+ left))
                            (signal-process (string-to-number pid) 'KILL)))))
                    (princ (format "left: %d\n" left)))))))
    (should (string-match-p "left: 0$" out))))

(ert-deftest cmacs-bacon-test-exec-redirections-are-not-the-editors ()
  "`exec' with redirections alone leaves the editor's descriptors alone.
bacon 0.5 makes them the shell's own, and there the shell is Emacs:
closing one could close its display."
  (skip-unless (cmacs-feature-p 'bacon))
  (skip-unless (file-directory-p "/proc/self/fd"))
  (let ((out (cmacs-bacon-tests--in-child
              '(progn
                 (bacon-start)
                 (let* ((fds (lambda () (sort (directory-files
                                               "/proc/self/fd" nil "^[0-9]")
                                              #'string<)))
                        (before (funcall fds)))
                   (dolist (line '("exec 9>/dev/null" "exec 4<&- 5<&- 6<&-"
                                   "builtin exec 7<&-" "exec >/dev/null"))
                     (bacon-eval line))
                   (princ (format "same: %S\n" (equal before (funcall fds))))
                   (princ (format "%S\n" (bacon-eval "echo alive"))))))))
    (should (string-match-p "same: t" out))
    (should (string-match-p "alive" out))))

(ert-deftest cmacs-bacon-test-shell-keeps-its-cwd-and-umask-to-itself ()
  "`cd' and `umask' last in the shell and do not touch Emacs.
Both belong to the process: `umask 0' made what Emacs saved afterwards
world-writable."
  (skip-unless (cmacs-feature-p 'bacon))
  (skip-unless (file-exists-p "/proc/self/cwd"))
  (let ((out (cmacs-bacon-tests--in-child
              '(let ((cwd (file-truename "/proc/self/cwd"))
                     (file (make-temp-name
                            (expand-file-name "bacon-umask"
                                              temporary-file-directory))))
                 (set-default-file-modes #o755)
                 (bacon-eval "cd /; umask 0")
                 (princ (format "cwd=%s umask=%o shell=%S,%S\n"
                                (equal cwd (file-truename "/proc/self/cwd"))
                                (default-file-modes)
                                (cdr (bacon-eval "pwd"))
                                (cdr (bacon-eval "umask"))))
                 (bacon-stop)
                 (ignore-errors (delete-file file))))))
    (should (string-match-p
             "^cwd=t umask=755 shell=\"/\n\",\"0000\n\"$" out))))

(ert-deftest cmacs-bacon-test-complete-and-environment-answer ()
  "Completion takes a prefix, and the environment is the environment."
  (skip-unless (cmacs-feature-p 'bacon))
  (unwind-protect
      (progn
        (bacon-start)
        (bacon-alias "exbaconalias" "true")
        (let ((all (bacon-complete "ex")))
          (dolist (name '("exit" "export" "exbaconalias"))
            (should (= 1 (cl-count name all :test #'equal))))
          (should-not (cl-remove-if (lambda (s) (string-prefix-p "ex" s))
                                    all)))
        (should-not (bacon-complete "no-such-command-anywhere"))
        (bacon-eval "export BACON_TEST_VAR='a=b'; false")
        (let ((env (bacon-environment)))
          (should (equal (cdr (assoc "BACON_TEST_VAR" env)) "a=b"))
          (should (assoc "PATH" env))
          (should (equal (cdr (assoc "?" env)) "1"))))
    (bacon-stop)))

(ert-deftest cmacs-bacon-test-batch-modes-report-the-status ()
  "`emacs --bacon' exits with the script's status, however it got it."
  (skip-unless (cmacs-feature-p 'bacon))
  (let* ((emacs (expand-file-name invocation-name invocation-directory))
         (script (make-temp-file "bacon-script"))
         (run (lambda (text &rest args)
                (with-temp-buffer
                  (insert text)
                  (apply #'call-process-region (point-min) (point-max) emacs
                         nil nil nil "--bacon" args)))))
    (unwind-protect
        (dolist (case '(("false" . 1) ("true" . 0) ("exit 3" . 3)
                        ("exit 3\ntrue" . 3) ("false\ntrue" . 0)))
          (with-temp-file script (insert (car case) "\n"))
          (ert-info ((car case))
            (should (equal (cdr case) (funcall run (concat (car case) "\n"))))
            (should (equal (cdr case) (funcall run "" script)))))
      (delete-file script))))

;; Edge cases
;; `bacon-eval' returns (RC . OUTPUT); the exit code is the car.
(ert-deftest cmacs-bacon-eval-empty-string ()
  "Evaluating empty string should return exit code 0."
  (skip-unless (fboundp 'bacon-eval))
  (should (= 0 (car (bacon-eval "")))))

(ert-deftest cmacs-bacon-eval-pipe ()
  "Pipe commands should execute."
  (skip-unless (fboundp 'bacon-eval))
  (should (integerp (car (bacon-eval "echo hello | cat")))))

(ert-deftest cmacs-bacon-eval-semicolons ()
  "Multiple commands separated by semicolons should work."
  (skip-unless (fboundp 'bacon-eval))
  (should (integerp (car (bacon-eval "true; true; true")))))

(ert-deftest cmacs-bacon-alias-overwrite ()
  "Setting an alias twice should overwrite the first."
  (skip-unless (fboundp 'bacon-alias))
  (bacon-start)
  (bacon-alias "test_alias_ow" "echo first")
  (bacon-alias "test_alias_ow" "echo second")
  (should (equal (bacon-alias "test_alias_ow") "echo second")))

(ert-deftest cmacs-bacon-source-nonexistent ()
  "Sourcing a nonexistent file should error."
  (skip-unless (fboundp 'bacon-source))
  (should-error (bacon-source "/nonexistent/file.bacon")))

(ert-deftest cmacs-bacon-start-stop-cycle ()
  "Starting and stopping multiple times should not leak."
  (skip-unless (and (fboundp 'bacon-start) (fboundp 'bacon-stop)))
  (dotimes (_ 3)
    (bacon-start)
    (should (bacon-running-p))
    (bacon-stop)
    (should-not (bacon-running-p))))

(ert-deftest cmacs-bacon-eval-c-type-check ()
  "bacon-eval-c requires a string."
  (skip-unless (fboundp 'bacon-eval-c))
  (should-error (bacon-eval-c 42))
  (should-error (bacon-eval-c nil)))


;;; IPC: the socketpair between the editor and its shell child

(ert-deftest cmacs-bacon-test-ipc-child-fd-is-released ()
  "The parent's copy of the child's socket end can be dropped.

`bacon-ipc-start' hands the child-side fd to the shell through the
environment; the parent kept its own copy of that fd for ever, so the
connection never read as closed when the shell exited and every start
leaked a descriptor.  `bacon-ipc-release-child-fd' closes it once the
child has forked."
  (skip-unless (cmacs-feature-p 'bacon))
  (skip-unless (fboundp 'bacon-ipc-release-child-fd))
  (let ((fd (bacon-ipc-start)))
    (unwind-protect
        (let ((link (format "/proc/self/fd/%d" fd)))
          (should (file-symlink-p link))
          (should (eq t (bacon-ipc-release-child-fd)))
          (should-not (file-symlink-p link))
          (should (null (bacon-ipc-release-child-fd))))
      (bacon-ipc-stop))))

(defconst cmacs-bacon-tests--ipc-client "
import json, socket, struct, sys
fd = int(sys.argv[1])
s = socket.socket(fileno=fd)
s.settimeout(20)
req = json.dumps({'id': 7, 'method': 'Eval',
                  'params': {'expression': '(make-string 600000 ?x)'}}).encode()
s.sendall(struct.pack('>I', len(req)) + req)
def read_exact(n):
    buf = b''
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise EOFError('peer closed after %d of %d bytes' % (len(buf), n))
        buf += chunk
    return buf
try:
    (n,) = struct.unpack('>I', read_exact(4))
    body = json.loads(read_exact(n))
    print('OK', len(body['result']))
except Exception as e:
    print('FAIL', type(e).__name__, e)
"
  "A synchronous IPC client, run in a child that inherits the child fd.")

(ert-deftest cmacs-bacon-test-ipc-reply-larger-than-the-socket-buffer ()
  "A reply bigger than the socket buffer arrives whole.

The parent's fd is non-blocking so reading never stalls the editor,
but the reply writer treated EAGAIN as a failure: a reply larger than
the kernel buffer went out truncated, the child read a length prefix
promising bytes that never came, and every later frame was misread.
The writer now waits for the socket to drain.  A 600 kB answer is
asked for by a separate process that inherits the child end, as the
shell does, and reads until the promised length arrives."
  (skip-unless (cmacs-feature-p 'bacon))
  (skip-unless (fboundp 'bacon-ipc-release-child-fd))
  (skip-unless (executable-find "python3"))
  (let* ((fd (bacon-ipc-start))
         (buf (generate-new-buffer " *bacon-ipc-client*"))
         proc)
    (unwind-protect
        (progn
          (setq proc (make-process
                      :name "bacon-ipc-client"
                      :command (list "python3" "-c"
                                     cmacs-bacon-tests--ipc-client
                                     (number-to-string fd))
                      :buffer buf
                      :noquery t))
          ;; The child has the fd now; our copy would only keep the
          ;; connection open after it exits.
          (bacon-ipc-release-child-fd)
          (let ((deadline (+ (float-time) 30.0)))
            (while (and (process-live-p proc) (< (float-time) deadline))
              (accept-process-output proc 0.1)
              (sit-for 0.05)))
          (should-not (process-live-p proc))
          (let ((out (with-current-buffer buf (buffer-string))))
            ;; prin1 of the string: 600000 x's plus the two quotes.
            (should (string-match-p "^OK 600002" out))))
      (when (and proc (process-live-p proc))
        (delete-process proc))
      (kill-buffer buf)
      (bacon-ipc-stop))))

(ert-deftest cmacs-bacon-test-cmacsgi-quotes-a-bare-letter ()
  "A cmacsgi argument that is a lone letter is a string, not a symbol.

The quoting heuristic passed anything made only of digits, signs, dots
and the letter e through unquoted as a number -- which made the single
word \"e\" a symbol, and `void-variable e' the answer to any command
that took it.  A number now needs a digit in it."
  (skip-unless (cmacs-feature-p 'bacon))
  (skip-unless (cmacs-feature-p 'gi))
  (skip-unless (= 0 (car (bacon-eval "cmacsgi --help"))))
  (gi-require "GLib" "2.0")
  (let ((rc (bacon-eval "cmacsgi call GLib utf8_strup e -1")))
    (should (= 0 (car rc)))
    (should (string-match-p "\"E\"" (cdr rc)))))

(ert-deftest cmacs-bacon-test-ipc-stop-from-its-own-request ()
  "A request that stops the connection it came on is answered, then it stops.
The connection was freed under the request being handled.  In a child,
which that could crash."
  (skip-unless (cmacs-feature-p 'bacon))
  (skip-unless (executable-find "python3"))
  (dolist (form '("(bacon-ipc-stop)" "(progn (bacon-ipc-start) nil)"))
    (with-temp-buffer
      (let ((status
             (call-process
              (expand-file-name invocation-name invocation-directory)
              nil t nil "--batch" "-Q" "--eval"
              (prin1-to-string
               `(let* ((fd (bacon-ipc-start))
                       (proc (make-process
                              :name "c" :noquery t
                              :command
                              (list "python3" "-c"
                                    ,(concat
                                      "import json,socket,struct,sys\n"
                                      "s=socket.socket(fileno=int(sys.argv[1]))\n"
                                      "s.settimeout(20)\n"
                                      "def frame(i,e):\n"
                                      " b=json.dumps({'id':i,'method':'Eval','params':{'expression':e}}).encode()\n"
                                      " return struct.pack('>I',len(b))+b\n"
                                      "s.sendall(frame(1,sys.argv[2])+frame(2,'(setq second t)'))\n"
                                      "d=b''\n"
                                      "while True:\n"
                                      " c=s.recv(4096)\n"
                                      " if not c: break\n"
                                      " d+=c\n"
                                      "n=struct.unpack('>I',d[:4])[0]\n"
                                      "print(json.loads(d[4:4+n]),len(d)-4-n)\n")
                                    (number-to-string fd) ,form)))
                       (end (+ (float-time) 25)))
                  (defvar second nil)
                  (set-process-filter proc (lambda (_ s) (princ s)))
                  (bacon-ipc-release-child-fd)
                  (while (and (process-live-p proc) (< (float-time) end))
                    (accept-process-output nil 0.05))
                  (accept-process-output nil 0.1)
                  (garbage-collect)
                  (bacon-ipc-stop)
                  (princ (format "second=%s\n" second)))))))
        (ert-info ((buffer-string) :prefix "child: ")
          (should (equal status 0))
          (should (string-match-p "'id': 1, 'result': 'nil'} 0$"
                                  (buffer-string)))
          (should (string-match-p "^second=nil$" (buffer-string))))))))

(ert-deftest cmacs-bacon-test-second-bacon-keeps-the-connection ()
  "\\[bacon] with a shell open shows it, and leaves its connection alone.
It made a new one first, which closed the one the shell was using."
  (require 'cmacs-bacon)
  (let* ((bacon-buffer-name " *bacon-test-shell*")
         (buf (get-buffer-create bacon-buffer-name))
         (proc (make-process :name "bacon-test" :buffer buf :noquery t
                             :command '("sleep" "60")))
         (calls nil))
    (unwind-protect
        (cl-letf (((symbol-function 'bacon-ipc-start)
                   (lambda () (push 'start calls) 9))
                  ((symbol-function 'bacon-ipc-release-child-fd)
                   (lambda () (push 'release calls)))
                  ((symbol-function 'cmacs-dbus-start) (lambda () "x"))
                  ((symbol-function 'pop-to-buffer)
                   (lambda (b &rest _) (push b calls)))
                  ((symbol-function 'require) #'ignore)
                  ((symbol-function 'vterm)
                   (lambda (&rest _)
                     (push (getenv "CMACS_IPC_FD") calls))))
          (bacon)
          (should (equal calls (list buf)))
          (delete-process proc)
          (setq calls nil)
          (let ((process-environment (copy-sequence process-environment)))
            (bacon)
            ;; The shell has the number; nothing started later does.
            (should-not (getenv "CMACS_IPC_FD")))
          (should (equal calls '(release "9" start))))
      (ignore-errors (delete-process proc))
      (when (get-buffer " *bacon-test-shell*")
        (kill-buffer " *bacon-test-shell*")))))

(ert-deftest cmacs-bacon-test-eval-output-is-its-own ()
  "What Emacs had still to write is not part of a command's output."
  (skip-unless (cmacs-feature-p 'bacon))
  (with-temp-buffer
    (let ((status
           (call-process
            (expand-file-name invocation-name invocation-directory)
            nil t nil "--batch" "-Q" "--eval"
            (prin1-to-string
             '(progn (bacon-start)
                     (princ "PENDING ")
                     (let ((out (cdr (bacon-eval "echo mine"))))
                       (princ (format "got=%S\n" out)))
                     (bacon-stop))))))
      (should (equal status 0))
      (should (string-match-p "PENDING got=\"mine\n\"" (buffer-string))))))

(provide 'cmacs-bacon-tests)
;;; cmacs-bacon-tests.el ends here
