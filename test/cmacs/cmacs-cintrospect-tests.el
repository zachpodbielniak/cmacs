;;; cmacs-cintrospect-tests.el --- Tests for cintrospect -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for the CMacs cintrospect subsystem (DWARF reader,
;; DEFUN registry walker, JIT, MCP gating).  Tests skip-unless the
;; feature is built in.

;;; Code:

(require 'ert)
(require 'cmacs)
(require 'cmacs-cintrospect)

(declare-function cmacs-feature-p "cmacs-glib-tests")

(defun cmacs-cintrospect-test--available-p ()
  "Return non-nil if the cintrospect subsystem is loaded."
  (and (fboundp 'cmacs-c-list-objects)
       (fboundp 'cmacs-c-symbol-info)))

(defun cmacs-cintrospect-test--jit-available-p ()
  "Return non-nil if Phase-2 JIT is functional (not stubbed)."
  (and (cmacs-cintrospect-test--available-p)
       (condition-case _
           (let ((h (cmacs-c-compile "Lisp_Object t_(void) { return Qt; }"
                                     "t_" "Lisp_Object(void)")))
             (cmacs-c-handle-dispose h)
             t)
         (cmacs-cintrospect-not-implemented nil)
         (error nil))))

(defun cmacs-cintrospect-test--cpatch-available-p ()
  "Return non-nil if cpatch is built in."
  (fboundp 'cmacs-c-patch-defun))

;;; ─── Tier 0: DWARF reader ──────────────────────────────────────

(ert-deftest cintro-symbol-info-known-defun ()
  "`cmacs-c-symbol-info' on a known DEFUN gives a populated plist."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let ((info (cmacs-c-symbol-info "Fbuffer_string")))
    (should info)
    (should (eq (plist-get info :kind) 'function))
    (should (> (plist-get info :addr) 0))
    (should (string= (plist-get info :symbol-name) "Fbuffer_string"))
    (should (string-match-p "editfns\\.c" (or (plist-get info :file) "")))
    (should (> (or (plist-get info :line) 0) 0))))

(ert-deftest cintro-symbol-info-missing ()
  "`cmacs-c-symbol-info' on a non-existent symbol returns nil."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (should-not (cmacs-c-symbol-info "this_symbol_does_not_exist_xyzzy")))

(ert-deftest cintro-type-info-lisp-subr ()
  "`cmacs-c-type-info' on Lisp_Subr returns the expected layout."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let ((info (cmacs-c-type-info "Lisp_Subr")))
    (should info)
    (should (eq (plist-get info :kind) 'struct))
    (should (> (plist-get info :size) 80))
    (let ((fields (plist-get info :fields)))
      (should (>= (length fields) 8))
      ;; The function-pointer union field should exist.
      (should (cl-find "function" fields
                       :key (lambda (f) (plist-get f :symbol-name))
                       :test #'string=))
      ;; min_args/max_args are 'short int'.
      (should (cl-find "min_args" fields
                       :key (lambda (f) (plist-get f :symbol-name))
                       :test #'string=)))))

(ert-deftest cintro-list-objects ()
  "`cmacs-c-list-objects' returns >= 10 entries with at least one having DWARF."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let ((objs (cmacs-c-list-objects)))
    (should (> (length objs) 10))
    (should (cl-some (lambda (o) (plist-get o :has-dwarf)) objs))))

(ert-deftest cintro-stack-trace-non-empty ()
  "`cmacs-c-stack-trace' returns at least one frame with file:line info."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let ((trace (cmacs-c-stack-trace 8)))
    (should trace)
    (should (cl-some (lambda (f) (plist-get f :function)) trace))))

;;; ─── DEFUN registry ─────────────────────────────────────────────

(ert-deftest cintro-list-defuns-finds-buffer-string ()
  "`cmacs-c-list-defuns' filtered by `buffer-*' includes buffer-string."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let ((rows (cmacs-c-list-defuns "buffer-*")))
    (should (cl-find "buffer-string" rows
                     :key (lambda (r) (plist-get r :symbol-name))
                     :test #'string=))))

(ert-deftest cintro-defun-info-source-resolution ()
  "`cmacs-c-defun-info' surfaces source location via DWARF."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let ((info (cmacs-c-defun-info 'buffer-string)))
    (should info)
    (should (string= (plist-get info :symbol-name) "buffer-string"))
    (should (or (string= (plist-get info :c-name) "buffer-string")
                (string= (plist-get info :c-name) "Fbuffer_string")))
    (should (> (plist-get info :fn-addr) 0))
    (should (string-match-p "editfns\\.c" (or (plist-get info :file) "")))))

(ert-deftest cintro-defun-info-non-defun-returns-nil ()
  "`cmacs-c-defun-info' on a variable that is not also a function returns nil.

Not `emacs-version', which this used to use: that is a variable *and* a
function (`emacs-version &optional here', in version.el), and under
`--with-native-compilation=aot' its .eln makes it a genuine `subr' -- so
the lookup was right to report it and the test was wrong to expect
otherwise.  It passed only in a tree where that .eln had not been built,
which made it a test of the build state rather than of the code."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (should-not (fboundp 'most-positive-fixnum))
  (should-not (cmacs-c-defun-info 'most-positive-fixnum)))

;;; ─── Address ↔ source ──────────────────────────────────────────

(ert-deftest cintro-addr-to-source-roundtrip ()
  "Round-trip a known DEFUN's address through addr-to-source."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let* ((info (cmacs-c-symbol-info "Fbuffer_string"))
         (addr (plist-get info :addr))
         (resolved (cmacs-c-addr-to-source addr)))
    (should resolved)
    (should (string-match-p "editfns\\.c" (nth 0 resolved)))
    (should (> (nth 1 resolved) 0))))

;;; ─── Tier 1: JIT (Phase 2) ──────────────────────────────────────

(ert-deftest cintro-jit-trivial-int ()
  "Trivial int(int,int) compile and call."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (let ((h (cmacs-c-compile "int sq(int x) { return x * x; }"
                            "sq" "int(int)")))
    (unwind-protect
        (should (= (cmacs-c-call h 7) 49))
      (cmacs-c-handle-dispose h))))

(ert-deftest cintro-jit-lisp-object-identity ()
  "Lisp_Object identity via JIT."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (let ((h (cmacs-c-compile "Lisp_Object id(Lisp_Object x) { return x; }"
                            "id" "Lisp_Object(Lisp_Object)")))
    (unwind-protect
        (progn
          (should (= (cmacs-c-call h 42) 42))
          (should (string= (cmacs-c-call h "hi") "hi"))
          (should (eq (cmacs-c-call h t) t)))
      (cmacs-c-handle-dispose h))))

(ert-deftest cintro-jit-fcons-roundtrip ()
  "JIT'd code can call into Emacs internals (Fcons)."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (let ((h (cmacs-c-compile
            (concat "Lisp_Object cell(Lisp_Object a, Lisp_Object b)"
                    "{ return Fcons(a, b); }")
            "cell" "Lisp_Object(Lisp_Object,Lisp_Object)")))
    (unwind-protect
        (should (equal (cmacs-c-call h 1 2) (cons 1 2)))
      (cmacs-c-handle-dispose h))))

(ert-deftest cintro-jit-many-signature ()
  "MANY-style signature dispatches correctly."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (let ((h (cmacs-c-compile
            (concat "Lisp_Object sum_args(ptrdiff_t n, Lisp_Object *args)"
                    "{ long t = 0;"
                    "  for (ptrdiff_t i = 0; i < n; i++)"
                    "    if (FIXNUMP(args[i])) t += XFIXNUM(args[i]);"
                    "  return make_fixnum(t); }")
            "sum_args" "Lisp_Object(ptrdiff_t,Lisp_Object*)")))
    (unwind-protect
        (should (= (cmacs-c-call h 1 2 3 4) 10))
      (cmacs-c-handle-dispose h))))

(ert-deftest cintro-jit-handle-info-roundtrip ()
  "`cmacs-c-handle-info' returns expected metadata."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (let* ((src "Lisp_Object foo(void) { return Qt; }")
         (h (cmacs-c-compile src "foo" "Lisp_Object(void)"))
         (info (cmacs-c-handle-info h)))
    (unwind-protect
        (progn
          (should (= (plist-get info :id) h))
          (should (string= (plist-get info :fn-name) "foo"))
          (should (string= (plist-get info :signature) "Lisp_Object(void)"))
          (should (> (plist-get info :fn-addr) 0))
          (should (string= (plist-get info :source) src)))
      (cmacs-c-handle-dispose h))))

(ert-deftest cintro-jit-compile-error-diagnostics ()
  "Compile errors raise `cmacs-cintrospect-compile-error' with diagnostics."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (should-error
   (cmacs-c-compile "syntax error;;;" "x" "Lisp_Object(void)")
   :type 'cmacs-cintrospect-compile-error))

(ert-deftest cintro-jit-dispose-twice-is-nil ()
  "Disposing a handle twice returns nil the second time."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (let ((h (cmacs-c-compile "Lisp_Object t_(void) { return Qt; }"
                            "t_" "Lisp_Object(void)")))
    (should (eq (cmacs-c-handle-dispose h) t))
    (should (null (cmacs-c-handle-dispose h)))))

;;; ─── Self-introspection: DWARF for JIT'd .so ────────────────────

(ert-deftest cintro-jit-dwarf-self-introspection ()
  "JIT'd functions are themselves DWARF-introspectable."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (let* ((unique-name (format "jit_self_%d" (random 1000000)))
         (src (format "Lisp_Object %s(void) { return Qt; }" unique-name))
         (h (cmacs-c-compile src unique-name "Lisp_Object(void)")))
    (unwind-protect
        (progn
          (should (eq (cmacs-c-call h) t))
          (let ((info (cmacs-c-symbol-info unique-name))
                (addr (plist-get (cmacs-c-handle-info h) :fn-addr)))
            (should (eql (plist-get info :addr) addr))
            (should (string-match-p "/cmacs-jit-.*\\.c\\'"
                                    (plist-get info :file)))
            (should (equal (nth 2 (cmacs-c-addr-to-source addr))
                           unique-name))))
      (cmacs-c-handle-dispose h))
    ;; Unloaded, it is not there any more either.
    (should-not (cmacs-c-symbol-info unique-name))))

;;; ─── Which symbol, which type ──────────────────────────────────

(ert-deftest cintro-symbol-info-skips-imports ()
  "A library function resolves to its definition, not to Emacs's import.
The import has no address, and patching it said \"not found\"."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (dolist (name '("g_strdup" "malloc"))
    (let ((info (cmacs-c-symbol-info name)))
      (skip-unless info)
      (should (eq (plist-get info :kind) 'function))
      (should (> (plist-get info :addr) 0)))))

(defun cmacs-cintrospect-test--namesakes ()
  "Two data symbols of one name at two addresses, as plists; or nil."
  (let ((rows (cl-remove-if-not
               (lambda (r) (and (eq (plist-get r :kind) 'data)
                                (memq (plist-get r :size) '(1 2 4 8))))
               (cmacs-c-list 'symbol "signals"))))
    (and (cdr rows)
         (/= (plist-get (car rows) :addr)
             (plist-get (car (last rows)) :addr))
         (list (car rows) (car (last rows))))))

(ert-deftest cintro-namesakes-are-told-apart-by-address ()
  "Every GObject file has a static `signals'; each row means its own."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let ((rows (cmacs-cintrospect-test--namesakes)))
    (skip-unless rows)
    (dolist (r rows)
      (let ((addr (plist-get r :addr)))
        (should (eql addr (plist-get (cmacs-c-symbol-info "signals" addr)
                                     :addr)))
        (should (stringp (cmacs-c-symbol-value "signals" 'hex addr)))))
    ;; An address that is no `signals' is nobody's.
    (should-not (cmacs-c-symbol-info "signals" 1))
    (should-not (cmacs-c-symbol-value "signals" nil 1))
    (should-error (cmacs-c-symbol-set-value "signals" 0 'int 1))))

(ert-deftest cintro-symbol-browser-keeps-the-address ()
  "The browser reads and edits the symbol of the row it is on."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let ((rows '((:symbol-name "signals" :kind data :size 4 :addr 16)
                (:symbol-name "signals" :kind data :size 4 :addr 32)))
        (cmacs-c-symbols-show-values t)
        written)
    (cl-letf (((symbol-function 'cmacs-c-list) (lambda (&rest _) rows))
              ((symbol-function 'cmacs-c-symbol-value)
               (lambda (_name &optional _format addr) addr))
              ((symbol-function 'cmacs-c-symbol-set-value)
               (lambda (&rest args) (setq written args)))
              ((symbol-function 'read-string) (lambda (&rest _) "7")))
      (with-temp-buffer
        (cmacs-c-symbols-mode)
        (cmacs-c--symbols-refresh)
        (tabulated-list-print)
        (goto-char (point-min))
        (forward-line 1)
        (should (equal (aref (tabulated-list-get-entry) 5) "32"))
        (cmacs-c--symbols-edit-at-point)
        (should (equal written '("signals" 7 int 32)))))))

(ert-deftest cintro-type-info-prefers-the-definition ()
  "A type is described by its definition, not by a `struct foo;'."
  (skip-unless (and (cmacs-cintrospect-test--available-p)
                    (cmacs-feature-p 'gowl)))
  (let ((info (cmacs-c-type-info "_GowlCompositor")))
    (skip-unless info)
    (should (eq (plist-get info :kind) 'struct))
    (should (> (plist-get info :size) 100))
    (should (> (length (plist-get info :fields)) 5))))

(ert-deftest cintro-lookups-never-use-the-network ()
  "A name that is nowhere does not make libdw ask a debuginfod server.
Fedora sets DEBUGINFOD_URLS for everybody, and the search goes through
every library: one download attempt each, on the main thread."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (let* ((asked 0)
         (home (make-temp-file "cmacs-debuginfod-" t))
         (server (make-network-process
                  :name "fake-debuginfod" :server t :family 'ipv4
                  :host "127.0.0.1" :service t :noquery t
                  :filter (lambda (proc _s)
                            (cl-incf asked)
                            (process-send-string
                             proc "HTTP/1.1 404 No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                            (delete-process proc)))))
    (unwind-protect
        (let* ((process-environment
                (append (list (format "DEBUGINFOD_URLS=http://127.0.0.1:%d/"
                                      (process-contact server :service))
                              (concat "DEBUGINFOD_CACHE_PATH=" home)
                              "DEBUGINFOD_TIMEOUT=5")
                        process-environment))
               (output "")
               (child (make-process
                       :name "cintro-child" :connection-type 'pipe :noquery t
                       :filter (lambda (_p s) (setq output (concat output s)))
                       :sentinel #'ignore
                       :command
                       (list (expand-file-name invocation-name
                                               invocation-directory)
                             "--batch" "-Q" "--eval"
                             (prin1-to-string
                              '(princ (format "@%S@"
                                              (list (cmacs-c-symbol-info "no_such_symbol_zq")
                                                    (cmacs-c-type-info "no_such_type_zq")
                                                    (length (cmacs-c-list-objects))))))))))
          (with-timeout (120 (delete-process child)
                             (ert-fail "the lookups did not finish"))
            (while (process-live-p child)
              (accept-process-output nil 0.1)))
          (accept-process-output child 0.1)
          (should (string-match "@(nil nil \\([0-9]+\\))@" output))
          (should (= asked 0)))
      (delete-process server)
      (delete-directory home t))))

(ert-deftest cintro-lookups-keep-no-descriptors ()
  "Going through every loaded object leaves none of their files open.
There are hundreds of .eln files, and Emacs may have 1024 descriptors."
  (skip-unless (and (cmacs-cintrospect-test--available-p)
                    (file-directory-p "/proc/self/fd")))
  (let ((objects (length (cmacs-c-list-objects))))
    (should-not (cmacs-c-symbol-info "no_such_symbol_zq"))
    (should (> objects 50))
    (should (< (length (directory-files "/proc/self/fd")) 50))))

;;; ─── Where C cannot be compiled ────────────────────────────────

(ert-deftest cintro-dashboard-says-why-the-jit-is-off ()
  "The dashboard shows the reason, not \"not yet implemented\"."
  (skip-unless (cmacs-cintrospect-test--available-p))
  (cl-letf (((symbol-function 'cmacs-c-compile)
             (lambda (&rest _)
               (signal 'cmacs-cintrospect-unavailable
                       '("needs the source tree" "/gone/src"))))
            ((symbol-function 'pop-to-buffer) #'ignore))
    (should-not (cmacs-c-jit-available-p))
    (unwind-protect
        (progn
          (cmacs-c-introspect)
          (with-current-buffer "*cmacs-c-introspect*"
            (should (string-match-p "JIT=OFF" (buffer-string)))
            (should (string-match-p "Not available: .*/gone/src"
                                    (buffer-string)))))
      (kill-buffer "*cmacs-c-introspect*"))))

(ert-deftest cintro-compile-without-the-source-tree-says-so ()
  "An installed Emacs has no headers to compile against, and says that.
In a sandbox where src/ holds the executable and nothing else."
  (skip-unless (and (cmacs-cintrospect-test--available-p)
                    (executable-find "bwrap")))
  (let* ((src (directory-file-name (file-truename invocation-directory)))
         (emacs (file-truename (expand-file-name invocation-name
                                                 invocation-directory)))
         (pdmp (file-truename (expand-file-name "emacs.pdmp" src))))
    (skip-unless (and (file-exists-p (expand-file-name "config.h" src))
                      (file-exists-p pdmp)))
    (with-temp-buffer
      (skip-unless (eq 0 (call-process "bwrap" nil nil nil
                                       "--dev-bind" "/" "/" "true")))
      (call-process
       "bwrap" nil t nil "--dev-bind" "/" "/"
       "--tmpfs" src
       "--ro-bind" emacs (expand-file-name "emacs" src)
       "--ro-bind" pdmp (expand-file-name "emacs.pdmp" src)
       (expand-file-name "emacs" src) "--batch" "-Q" "--eval"
       (prin1-to-string
        '(condition-case err
             (cmacs-c-compile "Lisp_Object t_(void) { return Qt; }" "t_")
           (error (princ (format "@%S@" err))))))
      (should (string-match-p
               "@(cmacs-cintrospect-unavailable \".*source tree.*@"
               (buffer-string))))))

;;; ─── Where the JIT keeps its files ─────────────────────────────
;;
;; `cmacs-c-compile' used to write /tmp/cmacs-jit-<id>.c and .so, with
;; ids restarting at 1 in every process: predictable names in a
;; world-writable directory.  Somebody else could create the name first
;; (as a link to write through, or as an object for this process to
;; dlopen), and two cmacs processes overwrote each other's files.  The
;; files now live in a directory private to the process.

(defun cmacs-cintrospect-test--compile-in-child ()
  "Compile one function in a child Emacs; return (SO-PATH DIR-MODES).
Nil when the child printed nothing usable."
  (with-temp-buffer
    (call-process
     (expand-file-name invocation-name invocation-directory) nil t nil
     "--batch" "-Q" "--eval"
     (prin1-to-string
      '(let* ((h (cmacs-c-compile "Lisp_Object t_(void) { return Qt; }"
                                  "t_" "Lisp_Object(void)"))
              (so (plist-get (cmacs-c-handle-info h) :so-path)))
         ;; Left undisposed on purpose: exit has to clean up.
         (princ (format "@@%S@@"
                        (list so (file-modes (file-name-directory so))))))))
    (goto-char (point-min))
    (and (re-search-forward "@@\\((.*)\\)@@" nil t)
         (car (read-from-string (match-string 1))))))

(ert-deftest cintro-jit-files-are-in-a-private-directory ()
  "The source and the object are in a 0700 directory of this process."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (let* ((h (cmacs-c-compile "Lisp_Object t_(void) { return Qt; }"
                             "t_" "Lisp_Object(void)"))
         (so (plist-get (cmacs-c-handle-info h) :so-path))
         (src (concat (file-name-sans-extension so) ".c"))
         (dir (file-name-directory so)))
    (unwind-protect
        (progn
          ;; Not a name anybody could have predicted and made first.
          (should-not (string-match-p "\\`/tmp/cmacs-jit-[0-9]+\\.so\\'" so))
          (should (string-match-p "/cmacs-jit-[A-Za-z0-9]\\{6\\}/[0-9]+\\.so\\'"
                                  so))
          ;; A real directory, ours, closed to everyone else.
          (should (file-directory-p dir))
          (should-not (file-symlink-p (directory-file-name dir)))
          (should (= (file-modes dir) #o700))
          (should (= (file-attribute-user-id (file-attributes dir))
                     (user-uid)))
          ;; Under the runtime directory when there is a usable one.
          (let ((runtime (getenv "XDG_RUNTIME_DIR")))
            (when (and runtime (file-name-absolute-p runtime)
                       (file-directory-p runtime)
                       (= (logand (file-modes runtime) #o077) 0))
              (should (string-prefix-p (file-name-as-directory
                                        (expand-file-name runtime))
                                       dir))))
          ;; The files themselves: regular, not links, the source 0600.
          (should (file-regular-p so))
          (should-not (file-symlink-p so))
          (should (file-regular-p src))
          (should-not (file-symlink-p src))
          (should (= (file-modes src) #o600)))
      (cmacs-c-handle-dispose h))
    ;; Unloading removes both.
    (should-not (file-exists-p so))
    (should-not (file-exists-p src))))

(ert-deftest cintro-jit-two-processes-do-not-share-files ()
  "Another cmacs gets another directory, and removes it when it exits.
Handle ids restart at 1 in every process, so with a shared directory the
second process's 1.so would be the first's."
  (skip-unless (cmacs-cintrospect-test--jit-available-p))
  (let* ((h (cmacs-c-compile "Lisp_Object t_(void) { return Qt; }"
                             "t_" "Lisp_Object(void)"))
         (ours (plist-get (cmacs-c-handle-info h) :so-path)))
    (unwind-protect
        (let* ((child (cmacs-cintrospect-test--compile-in-child))
               (theirs (car child)))
          (skip-unless (stringp theirs))
          (should-not (equal theirs ours))
          (should-not (equal (file-name-directory theirs)
                             (file-name-directory ours)))
          (should (= (cadr child) #o700))
          ;; The child never disposed its handle; exiting did the work.
          (should-not (file-exists-p theirs))
          (should-not (file-exists-p (file-name-directory theirs)))
          ;; And took nothing of ours with it.
          (should (file-exists-p ours))
          (should (eq (cmacs-c-call h) t)))
      (cmacs-c-handle-dispose h))))

(provide 'cmacs-cintrospect-tests)
;;; cmacs-cintrospect-tests.el ends here
