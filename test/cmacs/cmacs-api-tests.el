;;; cmacs-api-tests.el --- Tests for libcmacs-api and the cmacsgi verbs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; cmacs/api is reached from a crispy script (the DIRECT transport) and
;; from bacon's `cmacsgi' (the FD transport in the shell, DIRECT for
;; `bacon-eval').  Both are driven for real here.  A crash in this
;; library is a crash of the editor, so what used to be one runs in a
;; child process.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)

(declare-function bacon-start "cmacs-bacon.c")
(declare-function bacon-stop "cmacs-bacon.c")
(declare-function bacon-eval "cmacs-bacon.c")
(declare-function crispy-run "cmacs-crispy.c")

(defvar cmacs-api-tests-value nil "What a C script or a verb set.")
(defvar bookmark-default-file)
(defvar bookmark-alist)
(defvar bookmarks-already-loaded)
(defvar bookmark-watch-bookmark-file)

(declare-function bookmark-write-file "bookmark" (file))

(defun cmacs-api-tests--gi (command)
  "Run cmacsgi COMMAND through bacon and return (EXIT-CODE . OUTPUT).
A value is printed as Lisp prints it; a string is read back."
  (unless (cmacs-feature-p 'bacon)
    (ert-skip "Built without bacon"))
  (unwind-protect
      (progn (bacon-start)
             (let* ((result (bacon-eval (concat "cmacsgi " command)))
                    (output (string-trim (cdr result))))
               (cons (car result)
                     (if (string-prefix-p "\"" output)
                         (car (read-from-string output))
                       output))))
    (bacon-stop)))

(defun cmacs-api-tests--child (&rest args)
  "Run this Emacs with ARGS and return (STATUS . OUTPUT)."
  (with-temp-buffer
    (let ((process-environment
           (append '("CMACS_DBUS_NAME" "CMACS_IPC_FD" "DISPLAY"
                     "WAYLAND_DISPLAY")
                   process-environment)))
      (cons (apply #'call-process
                   (expand-file-name invocation-name invocation-directory)
                   nil t nil args)
            (buffer-string)))))

(defmacro cmacs-api-tests--with-script (var body-c &rest body)
  "Bind VAR to a C file whose main() is BODY-C, and run BODY."
  (declare (indent 2))
  `(let ((,var (make-temp-file "cmacs-api" nil ".c")))
     (unwind-protect
         (progn
           (with-temp-file ,var
             (insert "#include <cmacs-api.h>\n#include <unistd.h>\n"
                     "#include <sys/socket.h>\n"
                     "int main (int argc, char **argv)\n{\n"
                     ,body-c "\n}\n"))
           ,@body)
       (delete-file ,var))))

;;; A method that returns nothing is not a failure

(ert-deftest cmacs-api-test-open-direct ()
  "`cmacs_open' in a crispy script opens the file and returns 0.
FindFile gave NULL and no GError, and the caller read its message."
  (skip-unless (cmacs-feature-p 'crispy))
  (cmacs-api-tests--with-script script "
  CmacsApi *api = cmacs_api_new (NULL);
  gint rc = cmacs_open (api, argv[argc - 1]);
  cmacs_api_free (api);
  return rc;"
    (let* ((target (make-temp-file "cmacs-api-target"))
           (result (unwind-protect
                       (cmacs-api-tests--child
                        "-Q" "--batch" "--eval"
                        (format "(princ (format \"rc=%%S open=%%S\"
                                  (crispy-run %S %S)
                                  (and (find-buffer-visiting %S) t)))"
                                script target target))
                     (delete-file target))))
      (should (equal (car result) 0))
      (should (string-search "rc=0 open=t" (cdr result))))))

(ert-deftest cmacs-api-test-find-file-bacon ()
  "`cmacsgi find-file' opens the file, in a child for the crash it was."
  (skip-unless (cmacs-feature-p 'bacon))
  (let* ((target (make-temp-file "cmacs-api-target"))
         (result (unwind-protect
                     (cmacs-api-tests--child
                      "-Q" "--batch" "--eval"
                      (format "(progn (bacon-start)
                                 (princ (format \"rc=%%S open=%%S\"
                                  (car (bacon-eval \"cmacsgi find-file %s\"))
                                  (and (find-buffer-visiting %S) t))))"
                              target target))
                   (delete-file target))))
    (should (equal (car result) 0))
    (should (string-search "rc=0 open=t" (cdr result)))))

(ert-deftest cmacs-api-test-void-method-fd ()
  "Over the FD transport too, NULL and an error go together.
`emacs --crispy' has no in-process dispatch, so the script gets the FD
transport; it plays the editor itself, with the replies already in the
socket when the calls are made."
  (skip-unless (cmacs-feature-p 'crispy))
  (cmacs-api-tests--with-script script "
  static const gchar *replies[] = {
    \"{\\\"id\\\":1,\\\"result\\\":null}\",
    \"{\\\"id\\\":2,\\\"error\\\":\\\"no such thing\\\"}\" };
  CmacsApiTransport *t;
  GVariant *v;
  GError *err = NULL;
  gchar num[16];
  gint sv[2], i;

  if (socketpair (AF_UNIX, SOCK_STREAM, 0, sv) != 0)
    return 10;
  for (i = 0; i < 2; i++)
    {
      guint32 len = GUINT32_TO_BE ((guint32) strlen (replies[i]));
      if (write (sv[1], &len, 4) != 4
          || write (sv[1], replies[i], strlen (replies[i])) < 0)
        return 11;
    }
  g_snprintf (num, sizeof num, \"%d\", sv[0]);
  g_setenv (\"CMACS_IPC_FD\", num, TRUE);
  t = cmacs_api_transport_new (NULL);
  v = cmacs_api_transport_call (t, \"FindFile\",
                                g_variant_new (\"(s)\", \"/x\"), &err);
  if (v == NULL || err != NULL
      || !g_variant_is_of_type (v, G_VARIANT_TYPE_UNIT))
    return 12;
  v = cmacs_api_transport_call (t, \"FindFile\",
                                g_variant_new (\"(s)\", \"/x\"), &err);
  if (v != NULL || err == NULL)
    return 13;
  g_print (\"fd ok: %s\\n\", err->message);
  return 0;"
    (let ((result (cmacs-api-tests--child "--crispy" script)))
      (should (string-search "fd ok: no such thing" (cdr result)))
      (should (equal (car result) 0)))))

;;; What is a number

(ert-deftest cmacs-api-test-is-lisp-number ()
  "Exactly what the Lisp reader takes for a number is passed unquoted."
  (skip-unless (cmacs-feature-p 'crispy))
  (cmacs-api-tests--with-script script "
  CmacsApi *api = cmacs_api_new (NULL);
  gint rc = cmacs_set (api, \"cmacs-api-tests-value\", argv[argc - 1]);
  cmacs_api_free (api);
  return rc;"
    (dolist (text '("127.0.0.1" "1.2.3" "e" "E" "." "-" "+" "1e" "e5" "1e5e6"
                    "1-2" "-e" "" "1.e3" "0" "80" "-12" "+7" "1." "1.5"
                    ".5" "-.5" "1e3" "1.5e-3" "1E+2" "2024-01-02"))
      (setq cmacs-api-tests-value 'unset)
      (should (equal 0 (crispy-run script text)))
      (let ((read (and (not (string-empty-p text))
                       (car (ignore-errors (read-from-string text))))))
        (should (equal cmacs-api-tests-value
                       (if (numberp read) read text)))))
    (should (equal 0 (crispy-run script "t")))
    (should (eq cmacs-api-tests-value t))
    (should (equal 0 (crispy-run script "nil")))
    (should (eq cmacs-api-tests-value nil))))

(ert-deftest cmacs-api-test-cmacsgi-set-version ()
  "`cmacsgi set' stores a dotted value as a string."
  (should (equal 0 (car (cmacs-api-tests--gi
                         "set cmacs-api-tests-value 127.0.0.1"))))
  (should (equal cmacs-api-tests-value "127.0.0.1"))
  (should (equal 0 (car (cmacs-api-tests--gi
                         "set cmacs-api-tests-value 80"))))
  (should (equal cmacs-api-tests-value 80)))

;;; cmacsgi brigade

(ert-deftest cmacs-api-test-brigade-arguments ()
  "Every brigade verb gets its own arguments, not the words before them.
They read one place too early: `spawn \"fix it\"' started an agent on the
task \"spawn\", and `cancel t-42' asked for the result of \"cancel\"."
  (skip-unless (and (cmacs-feature-p 'bacon)
                    (require 'cmacs-brigade nil t)))
  (require 'cmacs-brigade-subagent)
  (require 'cmacs-brigade-mailbox nil t)
  (let (calls)
    (cl-letf (((symbol-function 'cmacs-brigade-call-tool)
               (lambda (tool json &rest _)
                 (push (cons tool (sort (json-parse-string
                                         json :object-type 'alist)
                                        :key #'car))
                       calls)
                 "ok")))
      (dolist (case
               '(("spawn \"fix the bug\" -a coder -m m1" "agent_spawn"
                  (agent . "coder") (model . "m1") (task . "fix the bug"))
                 ("status t-42" "agent_status" (id . "t-42"))
                 ("result t-42" "agent_result" (id . "t-42"))
                 ("result t-42 -t 3" "agent_result" (id . "t-42")
                  (turn . "3"))
                 ("cancel t-42" "agent_cancel" (id . "t-42"))
                 ("inbox t-42" "agent_inbox" (id . "t-42"))
                 ("close t-42" "agent_close" (id . "t-42"))
                 ("send t-42 hello" "agent_send" (id . "t-42")
                  (message . "hello"))
                 ("drop t-42" "agent_drop" (id . "t-42"))
                 ("drop t-42 1" "agent_drop" (id . "t-42") (index . "1"))
                 ("log t-42 -f 2 -k tool" "agent_log" (from_turn . "2")
                  (id . "t-42") (kinds . "tool"))
                 ("models ollama" "agent_models" (provider . "ollama"))))
        (setq calls nil)
        (should (equal 0 (car (cmacs-api-tests--gi
                               (concat "brigade " (car case))))))
        (should (equal calls (list (cdr case)))))
      ;; Without its argument a verb does nothing at all.
      (setq calls nil)
      (dolist (verb '("spawn" "cancel" "status" "send" "send t-42" "drop"
                      "log" "models"))
        (should-not (equal 0 (car (cmacs-api-tests--gi
                                   (concat "brigade " verb))))))
      (should-not calls))))

;;; cmacsgi search, replace

(defmacro cmacs-api-tests--in-buffer (text &rest body)
  "Run BODY in a buffer called \"api-test\" that holds TEXT."
  (declare (indent 1))
  `(let ((buffer (get-buffer-create "api-test")))
     (unwind-protect
         (with-current-buffer buffer
           (insert ,text)
           ,@body)
       (kill-buffer buffer))))

(ert-deftest cmacs-api-test-search-column ()
  "`cmacsgi search' gives LINE:COLUMN:MATCH, the column within its line.
It was counted from a line further on, and usually negative."
  (cmacs-api-tests--in-buffer "one\ntwo\n  gamma x gamma\nfour"
    (should (equal (cmacs-api-tests--gi "search -b api-test gamma")
                   '(0 . "3:2:gamma")))
    (should (equal (cmacs-api-tests--gi "search -b api-test one")
                   '(0 . "1:0:one")))
    (should (equal (cmacs-api-tests--gi "search -b api-test -r 'u[a-z]'")
                   '(0 . "4:2:ur")))
    (should (equal (cmacs-api-tests--gi "search -b api-test absent")
                   '(0 . "no match")))))

(ert-deftest cmacs-api-test-replace-is-literal ()
  "A replacement goes in as typed, backslashes and case included."
  (dolist (case '(("replace -b api-test alpha 'C:\\new\\1'" "C:\\new\\1 Beta")
                  ("replace -b api-test alpha 'a\\&b'" "a\\&b Beta")
                  ;; -r keeps the group references, but not the case.
                  ("replace -b api-test -r '\\(B\\)eta' '\\1x'" "alpha Bx")
                  ("replace -b api-test -r Beta gamma" "alpha gamma")))
    (cmacs-api-tests--in-buffer "alpha Beta"
      (should (equal (cmacs-api-tests--gi (car case)) '(0 . "1")))
      (should (equal (buffer-string) (cadr case))))))

;;; cmacsgi vc blame, mark list

(ert-deftest cmacs-api-test-vc-blame ()
  "`cmacsgi vc blame' shows blame, not git's usage text."
  (skip-unless (executable-find "git"))
  (let* ((dir (file-name-as-directory (make-temp-file "cmacs-api" t)))
         (default-directory dir)
         (git (lambda (&rest args)
                (apply #'call-process "git" nil nil nil
                       "-c" "user.name=Somebody" "-c" "user.email=a@b"
                       "-c" "commit.gpgsign=false" args))))
    (unwind-protect
        (progn
          (write-region "a line\n" nil (concat dir "f") nil 'quiet)
          (funcall git "init" "-q")
          (funcall git "add" "f")
          (funcall git "commit" "-q" "--no-verify" "-m" "x")
          (let ((out (cdr (cmacs-api-tests--gi "vc blame f"))))
            (should (string-search "Somebody" out))
            (should (string-search "a line" out)))
          (let ((buffer (find-file-noselect (concat dir "f"))))
            (unwind-protect
                (with-current-buffer buffer
                  (should (string-search
                           "a line"
                           (cdr (cmacs-api-tests--gi "vc blame")))))
              (kill-buffer buffer))))
      (delete-directory dir t))))

(ert-deftest cmacs-api-test-mark-list-loads-the-file ()
  "`cmacsgi mark list' reads the bookmark file when nothing has yet."
  (skip-unless (cmacs-feature-p 'bacon))
  (require 'bookmark)
  (let* ((file (make-temp-file "cmacs-api-bm"))
         (bookmark-default-file file)
         (bookmark-watch-bookmark-file nil)
         (bookmark-alist '(("mybm" (filename . "/etc/hostname")
                            (position . 1))))
         (bookmarks-already-loaded t))
    (unwind-protect
        (progn
          (bookmark-write-file file)
          (setq bookmark-alist nil bookmarks-already-loaded nil)
          (should (equal (cmacs-api-tests--gi "mark list")
                         '(0 . "mybm\t/etc/hostname\t1"))))
      (delete-file file))))

(provide 'cmacs-api-tests)

;;; cmacs-api-tests.el ends here
