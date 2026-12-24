;;; cmacs-gowl-lock-tests.el --- The gowl lock: order, signals, lifetimes -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Guards for the 2026-12-11 gowl bug hunt (items 7, 8, 10, 11, 13,
;; 35-42), on top of the lock guards in cmacs-gowl-tests.el.
;;
;; Most of these read the C sources, because what they protect is the
;; ORDER of calls inside a function -- "the lock is taken before the
;; first question to the compositor", "nothing that signals runs
;; between a plain lock and its unlock" -- and no headless run proves
;; an order; it only fails on the rare interleaving that hits the
;; race.  The older guards asked whether a lock appeared anywhere in a
;; DEFUN's chunk of text, which is how twenty-five DEFUNs read the
;; focused monitor, a client's geometry or the module set before
;; locking.  `cmacs-gowl-lock-test-no-compositor-reach-before-the-lock'
;; instead finds the first lock in each DEFUN's body and walks every
;; call made before it, following the static helpers defined in the
;; gowl glue (`gowl_resolve_monitor' reaches the focused client
;; through `gowl_get_focused_monitor') down to the first call into
;; gowl or wlroots.
;;
;; The C reader below is deliberately small: comments, strings and
;; character literals are blanked (positions kept, so DEFUN names can
;; still be read off the original text), and a function is a `{' in
;; column 0 up to its matching brace.  That is the shape GNU style
;; gives every function in these files.
;;
;; The last test runs a real compositor in a child cmacs, headless,
;; for what can be shown at run time: a signal from inside the old
;; plain lock of `gowl-set-layout' no longer wedges the session,
;; `gowl-start' twice attaches, and `gowl-stop' from inside an Elisp
;; layout refuses instead of deadlocking.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

;; New in this change; an older binary does not have it, and the test
;; that calls it skips there.
(declare-function gowl-clipboard-transient-p "cmacs-gowl.c" ())

(defconst cmacs-gowl-lock-tests--this-file
  (or load-file-name buffer-file-name)
  "This file, captured at load time; `load-file-name' is nil in a test.")

(defun cmacs-gowl-lock-tests--source-file (relative)
  "Absolute path of RELATIVE in the cmacs tree, or nil when absent."
  (let* ((here (or cmacs-gowl-lock-tests--this-file
                   (locate-library "cmacs-gowl-lock-tests")))
         (root (and here (expand-file-name "../.." (file-name-directory here))))
         (file (and root (expand-file-name relative root))))
    (and file (file-readable-p file) file)))

(defconst cmacs-gowl-lock-tests--glue-files
  '("cmacs/gowl/cmacs-gowl.c"
    "cmacs/gowl/cmacs-gowl-pointer.c"
    "cmacs/gowl/cmacs-gowl-textfield.c"
    "cmacs/gowl/cmacs-gowl-bar-slots.c"
    "cmacs/gowl/cmacs-gowl-pointer-history.c")
  "The C files whose DEFUNs reach the compositor from Emacs's thread.")

;;; A small C reader

(defun cmacs-gowl-lock-tests--blank-c (text)
  "Return TEXT with comments, strings and char literals blanked.
Every character of a comment or a literal's contents becomes a space
\(newlines stay), so positions are those of TEXT: a name found in the
blanked copy can be read back from the original."
  ;; A vector of characters, not a copy of the string: `aset' cannot
  ;; put a space where a multibyte character was in a string.
  (let ((out (vconcat text))
        (i 0)
        (n (length text)))
    (cl-flet ((blank (from to)
                (cl-loop for k from from below (min to n)
                         unless (eq (aref out k) ?\n)
                         do (aset out k ?\s))))
      (while (< i n)
        (let ((c (aref text i)))
          (cond
           ;; /* ... */
           ((and (eq c ?/) (< (1+ i) n) (eq (aref text (1+ i)) ?*))
            (let ((end (string-search "*/" text (+ i 2))))
              (setq end (if end (+ end 2) n))
              (blank i end)
              (setq i end)))
           ;; // ... (not used in these files, but cheap to honour)
           ((and (eq c ?/) (< (1+ i) n) (eq (aref text (1+ i)) ?/))
            (let ((end (or (string-search "\n" text i) n)))
              (blank i end)
              (setq i end)))
           ;; "..." and '...': keep the quotes, blank the contents.
           ((memq c '(?\" ?\'))
            (let ((j (1+ i)))
              (while (and (< j n) (not (eq (aref text j) c)))
                (setq j (if (eq (aref text j) ?\\) (+ j 2) (1+ j))))
              (blank (1+ i) j)
              (setq i (min n (1+ j)))))
           (t (setq i (1+ i)))))))
    (concat out)))

(defun cmacs-gowl-lock-tests--match-brace (text open)
  "Position just past the brace matching the `{' at OPEN in TEXT."
  (let ((depth 0) (i open) (n (length text)) (end nil))
    (while (and (< i n) (not end))
      (pcase (aref text i)
        (?\{ (setq depth (1+ depth)))
        (?\} (setq depth (1- depth))
             (when (zerop depth) (setq end (1+ i)))))
      (setq i (1+ i)))
    (or end n)))

(defun cmacs-gowl-lock-tests--functions (relative)
  "Functions defined in RELATIVE, as plists.
Each is (:name NAME :defun LISP-NAME-OR-NIL :body BLANKED-BODY
:file RELATIVE).  NAME is the C name (`Fgowl_stop' for a DEFUN);
LISP-NAME is the DEFUN's Lisp name."
  (let ((file (cmacs-gowl-lock-tests--source-file relative))
        (result nil))
    (when file
      (let* ((orig (with-temp-buffer
                     (insert-file-contents file)
                     (buffer-string)))
             (text (cmacs-gowl-lock-tests--blank-c orig))
             (start 0))
        (while (string-match "^{" text start)
          (let* ((open (match-beginning 0))
                 (close (cmacs-gowl-lock-tests--match-brace text open))
                 (head-start (max 0 (- open 2000)))
                 (head (substring text head-start open))
                 name defun)
            ;; The nearest header: a DEFUN line, or a name in column 0
            ;; followed by its parameter list (GNU style) -- and only
            ;; when nothing but that header lies between it and the
            ;; brace: no `;' (a prototype) and no `}' in column 0 (the
            ;; end of something else).  A struct definition has no
            ;; such header and is skipped.
            (let* ((last-defun (let ((pos nil) (s 0))
                                 (while (string-match "^DEFUN (" head s)
                                   (setq pos (match-beginning 0)
                                         s (match-end 0)))
                                 pos))
                   (last-fn (let ((pos nil) (nm nil) (s 0))
                              (while (string-match
                                      "^\\([A-Za-z_][A-Za-z0-9_]*\\) ?("
                                      head s)
                                (setq pos (match-beginning 0)
                                      nm (match-string 1 head)
                                      s (match-end 0)))
                              (and pos (cons pos nm))))
                   (clean-from (lambda (pos)
                                 (let ((between (substring head pos)))
                                   (not (or (string-search ";" between)
                                            (string-match-p "^}" between)))))))
              (cond
               ((and last-defun
                     ;; `>=': the DEFUN line itself is also a name in
                     ;; column 0 followed by a paren.
                     (or (null last-fn) (>= last-defun (car last-fn)))
                     (funcall clean-from last-defun))
                ;; The Lisp and C names, read from the original text
                ;; (the blanked copy has no string contents).
                (let ((line (substring orig (+ head-start last-defun)
                                       (min (length orig)
                                            (+ head-start last-defun 300)))))
                  (when (string-match
                         "DEFUN (\"\\([^\"]+\\)\",[ \t\n]*\\([A-Za-z0-9_]+\\)"
                         line)
                    (setq defun (match-string 1 line)
                          name (match-string 2 line)))))
               ((and last-fn
                     (or (null last-defun) (> (car last-fn) last-defun))
                     (funcall clean-from (car last-fn))
                     (not (member (cdr last-fn)
                                  '("if" "while" "for" "switch"))))
                (setq name (cdr last-fn)))))
            (when name
              (push (list :name name :defun defun
                          :body (substring text (1+ open) (1- close))
                          :file relative)
                    result))
            (setq start close)))))
    (nreverse result)))

(defun cmacs-gowl-lock-tests--all-functions ()
  "Every function in the glue files, as `cmacs-gowl-lock-tests--functions'."
  (apply #'append
         (mapcar #'cmacs-gowl-lock-tests--functions
                 cmacs-gowl-lock-tests--glue-files)))

(defconst cmacs-gowl-lock-tests--lock-rx
  (rx (or (seq "cmacs_gowl_lock_scoped" (* blank) "(")
          (seq "cmacs_gowl_lock" (* blank) "(" (* blank) ")")
          (seq "pthread_mutex_lock" (* blank) "(" (* blank)
               "&cmacs_gowl_mutex")))
  "A call that takes the gowl lock.")

(defconst cmacs-gowl-lock-tests--unlock-rx
  (rx (or (seq "cmacs_gowl_unlock" (* blank) "(" (* blank) ")")
          (seq "pthread_mutex_unlock" (* blank) "(" (* blank)
               "&cmacs_gowl_mutex")))
  "A call that releases a plain gowl lock.")

(defconst cmacs-gowl-lock-tests--exempt
  '(;; NOT `gowl_resolve_client': it asks whether the window is
    ;; destroyed, which the dispatch thread sets under the lock, so a
    ;; DEFUN that resolved first could pass the refusal, lose the window
    ;; and then hand gowl a destroyed client (hunt 3, F7).
    ;; Takes the gowl lock itself, around the only shared part.
    "gowl_embed_view_free"
    ;; A static list of names compiled into gowl.
    "gowl_palette_builtin_names"
    ;; Encodes caller-owned pixels to a file.
    "gowl_compositor_save_png"
    ;; Parses a key string with xkbcommon; no compositor state.
    "gowl_keybind_parse")
  "gowl calls a DEFUN may make before taking the gowl lock.
The tray and gabbrev families are exempt by prefix: each has its own
lock.  Keep in step with `cmacs-gowl-tests--lock-free-gowl-calls'.")

(defun cmacs-gowl-lock-tests--calls (body)
  "The calls in BODY, as (POSITION . NAME), in order."
  (let ((calls nil) (start 0) (case-fold-search nil))
    (while (string-match "\\_<\\([A-Za-z_][A-Za-z0-9_]*\\)[ \t\n]*(" body start)
      (push (cons (match-beginning 0) (match-string 1 body)) calls)
      (setq start (match-end 0)))
    (nreverse calls)))

(defun cmacs-gowl-lock-tests--unlocked-reach (fn table memo &optional stack)
  "Calls into gowl or wlroots FN makes before its first lock.
TABLE maps C names of the glue's own non-DEFUN functions to their
plists; a call to one of those is followed, and what it reaches before
ITS first lock counts.  MEMO caches by name; STACK stops recursion.
Returns a list of strings like \"helper->gowl_x\"."
  (let ((name (plist-get fn :name)))
    (or (gethash name memo)
        (if (member name stack)
            nil
          (let* ((body (plist-get fn :body))
                 (case-fold-search nil)
                 (lock (and (string-match cmacs-gowl-lock-tests--lock-rx body)
                            (match-beginning 0)))
                 (found nil))
            (dolist (call (cmacs-gowl-lock-tests--calls body))
              (let ((pos (car call)) (callee (cdr call)))
                (when (and (or (null lock) (< pos lock))
                           (not (member callee cmacs-gowl-lock-tests--exempt))
                           (not (string-prefix-p "gowl_tray_" callee))
                           (not (string-prefix-p "gowl_gabbrev_" callee))
                           (not (string-prefix-p "cmacs_gowl_lock" callee)))
                  (let ((local (gethash callee table)))
                    (cond
                     (local
                      (let ((sub (cmacs-gowl-lock-tests--unlocked-reach
                                  local table memo (cons name stack))))
                        (when sub
                          (push (concat callee "->" (car sub)) found))))
                     ((string-match-p "\\`\\(gowl\\|wlr\\|wl\\)_" callee)
                      (push callee found)))))))
            (setq found (nreverse found))
            (puthash name found memo)
            found)))))

;;; Item 13: no question to the compositor before the lock

(ert-deftest cmacs-gowl-lock-test-no-compositor-reach-before-the-lock ()
  "Every DEFUN takes the gowl lock before its first call into gowl.

Item 13 of the 2026-12-11 hunt: about twenty-five DEFUNs did lock, so
the older guards passed them, but only AFTER asking the compositor
something -- the focused monitor (`gowl_resolve_monitor' with a nil
argument walks the live client and monitor lists through
`gowl_get_focused_monitor'), a client's geometry, the workspace
provider, the module set.  A window closing or an output going away
on the dispatch thread between that question and the lock is a
use-after-free on Emacs's thread.

This finds the first lock in each DEFUN body and every call before
it, following the glue's own static helpers to whatever they reach
before THEIR first lock.  `gowl-start' (the compositor does not exist
yet when it reaches gowl) and `gowl-stop' (it joins the dispatch
thread, see `cmacs-gowl-test-compositor-defuns-take-the-lock') are the
exceptions."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (let* ((fns (cmacs-gowl-lock-tests--all-functions))
         (table (make-hash-table :test #'equal))
         (memo (make-hash-table :test #'equal))
         (defuns 0)
         (offenders nil))
    (dolist (fn fns)
      (unless (plist-get fn :defun)
        (puthash (plist-get fn :name) fn table)))
    (dolist (fn fns)
      (let ((lisp-name (plist-get fn :defun)))
        (when lisp-name
          (setq defuns (1+ defuns))
          (unless (member lisp-name '("gowl-start" "gowl-stop"))
            (let ((reach (cmacs-gowl-lock-tests--unlocked-reach
                          fn table memo)))
              (when reach
                (push (format "%s: %s (%s)" (plist-get fn :file) lisp-name
                              (string-join (seq-take reach 3) ", "))
                      offenders)))))))
    ;; Every offender at once.
    (should (equal (nreverse offenders) nil))
    ;; Sanity: the reader found the DEFUNs, so the check above is not
    ;; vacuously true.
    (should (> defuns 300))))

(ert-deftest cmacs-gowl-lock-test-reader-sees-a-known-offence ()
  "The walk above would catch the shape it exists for.
A guard that parses C badly passes everything.  Feed it a made-up
DEFUN that asks for the focused monitor through a helper before
locking, and one that locks first; only the first may be reported."
  (let* ((src (concat
               "static GowlMonitor *\nhelper (void)\n{\n"
               "  return gowl_compositor_get_focused_client (c);\n}\n\n"
               "DEFUN (\"bad\", Fbad, Sbad, 0, 0, 0,\n"
               "       doc: /* x */)\n  (void)\n{\n"
               "  GowlMonitor *m = helper ();\n"
               "  specpdl_ref k = cmacs_gowl_lock_scoped ();\n"
               "  return unbind_to (k, Qnil);\n}\n\n"
               "DEFUN (\"good\", Fgood, Sgood, 0, 0, 0,\n"
               "       doc: /* x */)\n  (void)\n{\n"
               "  specpdl_ref k = cmacs_gowl_lock_scoped ();\n"
               "  GowlMonitor *m = helper ();\n"
               "  return unbind_to (k, Qnil);\n}\n"))
         (file (make-temp-file "cmacs-gowl-lock-reader" nil ".c" src)))
    (unwind-protect
        (cl-letf (((symbol-function 'cmacs-gowl-lock-tests--source-file)
                   (lambda (_relative) file)))
          (let* ((fns (cmacs-gowl-lock-tests--functions "x.c"))
                 (table (make-hash-table :test #'equal))
                 (memo (make-hash-table :test #'equal)))
            (dolist (fn fns)
              (unless (plist-get fn :defun)
                (puthash (plist-get fn :name) fn table)))
            (should (equal (mapcar (lambda (f) (plist-get f :defun)) fns)
                           '(nil "bad" "good")))
            (should (equal (cmacs-gowl-lock-tests--unlocked-reach
                            (nth 1 fns) table memo)
                           '("helper->gowl_compositor_get_focused_client")))
            (should-not (cmacs-gowl-lock-tests--unlocked-reach
                         (nth 2 fns) table memo))))
      (delete-file file))))

;;; Item 10: nothing that signals between a plain lock and its unlock

(defconst cmacs-gowl-lock-tests--signalling-rx
  (rx symbol-start
      (or "error" "xsignal" "xsignal0" "xsignal1" "xsignal2" "xsignal3"
          "Fsignal" "signal_error" "wrong_type_argument"
          "args_out_of_range" "cmacs_gowl_signal_gerror"
          "gowl_resolve_monitor" "gowl_resolve_client"
          (seq "CHECK_" (+ (any "A-Z_"))))
      symbol-end (* blank) "(")
  "Calls that can longjmp out of a C function.")

(defconst cmacs-gowl-lock-tests--lisp-rx
  (rx symbol-start
      (or "message" "message1" "message3" "Fmessage" "message_with_string"
          "Ffuncall" "call0" "call1" "call2" "call3" "call4" "safe_call"
          "safe_calln" "safe_funcall" "Feval" "eval_sub")
      symbol-end (* blank) "(")
  "Calls that run Lisp, or redisplay through the echo area.")

(ert-deftest cmacs-gowl-lock-test-plain-lock-regions-cannot-signal ()
  "No plain gowl lock is held across anything that signals or runs Lisp.

Item 10: `gowl-set-layout' resolved its monitor argument between a
plain `cmacs_gowl_lock' and `cmacs_gowl_unlock'.  `gowl_resolve_monitor'
signals on an argument that is not a monitor, `error' longjmps past the
unlock, the mutex stays held, and the dispatch thread blocks on it for
good: one `(gowl-set-layout \"tile\" \"DP-1\")' froze the desktop.  A
region that can signal has to use `cmacs_gowl_lock_scoped'.

Item 39 is the other half: Lisp under a plain lock (the echo area
included) stalls every frame of the session for as long as it runs.

Checked in the glue files and the RPC dispatch, each region bounded
by the end of its function."
  (let ((offenders nil) (regions 0))
    (dolist (relative (append cmacs-gowl-lock-tests--glue-files
                              '("cmacs/glib/cmacs-eval-dispatch.c")))
      (dolist (fn (cmacs-gowl-lock-tests--functions relative))
        (let ((body (plist-get fn :body))
              (start 0)
              (case-fold-search nil))
          ;; The scoped lock's own body locks and returns; it is the
          ;; one place a lock is meant to outlive its function.
          (unless (equal (plist-get fn :name) "cmacs_gowl_lock_scoped")
            (while (string-match
                    (rx (or (seq "cmacs_gowl_lock" (* blank) "(" (* blank) ")")
                            (seq "pthread_mutex_lock" (* blank) "("
                                 (* blank) "&cmacs_gowl_mutex")))
                    body start)
              (let* ((from (match-end 0))
                     (to (if (string-match cmacs-gowl-lock-tests--unlock-rx
                                           body from)
                             (match-beginning 0)
                           (length body)))
                     (region (substring body from to)))
                (setq regions (1+ regions))
                (when (string-match cmacs-gowl-lock-tests--signalling-rx
                                    region)
                  (push (format "%s: %s signals under a plain lock (%s)"
                                relative (plist-get fn :name)
                                (match-string 0 region))
                        offenders))
                (when (string-match cmacs-gowl-lock-tests--lisp-rx region)
                  (push (format "%s: %s runs Lisp under a plain lock (%s)"
                                relative (plist-get fn :name)
                                (match-string 0 region))
                        offenders))
                (setq start to)))))))
    (should (equal (nreverse offenders) nil))
    (should (> regions 50))))

(ert-deftest cmacs-gowl-lock-test-no-echo-area-under-a-scoped-lock ()
  "A DEFUN holding the scoped lock reports through the helper.
Item 39: `gowl-set-all-alpha' and `gowl-dropdown-toggle' called
`message' with the scoped lock held -- redisplay, hooks, fontification,
all while the compositor waits.  They now go through
`cmacs_gowl_unbind_to_and_message', which releases the lock first."
  (let ((offenders nil))
    (dolist (relative cmacs-gowl-lock-tests--glue-files)
      (dolist (fn (cmacs-gowl-lock-tests--functions relative))
        (let ((body (plist-get fn :body)) (case-fold-search nil))
          (when (and (string-match-p "cmacs_gowl_lock_scoped" body)
                     (string-match
                      (rx symbol-start
                          (or "message" "message1" "message3" "Fmessage")
                          symbol-end (* blank) "(")
                      body))
            (push (format "%s: %s" relative (plist-get fn :name))
                  offenders)))))
    (should (equal offenders nil))))

;;; Items 8 and 39: `gowl-stop'

(defun cmacs-gowl-lock-tests--function (relative name)
  "The plist of function NAME (C name) in RELATIVE, or nil."
  (seq-find (lambda (fn) (equal (plist-get fn :name) name))
            (cmacs-gowl-lock-tests--functions relative)))

(ert-deftest cmacs-gowl-lock-test-stop-joins-before-closing-the-socket ()
  "`gowl-stop' stops the dispatch thread before the IPC shutdown.
Item 8: the listener is an event source on the compositor's loop, run
by the dispatch thread, which may be inside it -- accepting, answering,
pushing an event to the bar -- when Emacs's thread freed it.  And it
refuses to run with the lock held (from an Elisp layout, say), since
the join would wait on that lock forever."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (let* ((fn (cmacs-gowl-lock-tests--function "cmacs/gowl/cmacs-gowl.c"
                                              "Fgowl_stop"))
         (body (plist-get fn :body)))
    (should body)
    (let ((join (string-search "cmacs_gowl_stop_thread" body))
          (ipc (string-search "cmacs_gowl_ipc_shutdown" body))
          (depth (string-search "cmacs_gowl_lock_depth" body)))
      (should join)
      (should ipc)
      (should (< join ipc))
      ;; The refusal comes before the join.
      (should depth)
      (should (< depth join)))))

;;; Item 36: the dispatch thread is woken after Emacs's thread unlocks

(ert-deftest cmacs-gowl-lock-test-unlock-wakes-the-dispatch-thread ()
  "Releasing the lock from Emacs's thread wakes the dispatch thread.
Item 36: it sleeps in poll() on the event loop fd and the wake eventfd
only.  Events a DEFUN queued for clients, and frames scheduled through
an idle source, waited for some unrelated event -- an MCP click could
wait seconds.  And the eventfd is never closed, since any thread may
write it from `cmacs_gowl_unlock'."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (let ((unlock (plist-get (cmacs-gowl-lock-tests--function
                            "cmacs/gowl/cmacs-gowl.c" "cmacs_gowl_unlock")
                           :body))
        (all (mapconcat (lambda (fn) (plist-get fn :body))
                        (cmacs-gowl-lock-tests--functions
                         "cmacs/gowl/cmacs-gowl.c")
                        "\n")))
    (should unlock)
    (should (string-match-p "cmacs_gowl_wake_dispatch" unlock))
    (should (string-match-p "cmacs_gowl_on_dispatch_thread" unlock))
    (should-not (string-match-p "close (cmacs_gowl_wake_fd)" all))
    ;; Main-thread paths take the lock through the counted wrappers,
    ;; or the outermost release is invisible: only the dispatch loop
    ;; and the wrappers themselves touch the mutex directly.
    (dolist (fn (cmacs-gowl-lock-tests--functions "cmacs/gowl/cmacs-gowl.c"))
      (unless (member (plist-get fn :name)
                      '("cmacs_gowl_lock" "cmacs_gowl_unlock"
                        "cmacs_gowl_dispatch_thread"
                        "cmacs_gowl_mutex_init"))
        (ert-info ((plist-get fn :name))
          (should-not (string-match-p "pthread_mutex_\\(un\\)?lock"
                                      (plist-get fn :body))))))))

;;; Item 38: per-compositor state is forgotten

(ert-deftest cmacs-gowl-lock-test-forget-resets-signal-connections ()
  "`gowl-stop' forgets which compositor got the D-Bus signals.
Item 38: a function-local static was never reset, so a new compositor
allocated at the old one's address got no D-Bus signals, and no
focus-token watch."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (let ((forget (plist-get (cmacs-gowl-lock-tests--function
                            "cmacs/gowl/cmacs-gowl.c"
                            "cmacs_gowl_forget_compositor_state")
                           :body))
        (connect (plist-get (cmacs-gowl-lock-tests--function
                             "cmacs/gowl/cmacs-gowl.c"
                             "cmacs_gowl_connect_dbus_signals")
                            :body)))
    (should forget)
    (should connect)
    (should (string-match-p "cmacs_gowl_signals_connected_for = NULL" forget))
    (should-not (string-match-p "static gpointer" connect))))

;;; Item 11: the focus token never names a client that is gone

(ert-deftest cmacs-gowl-lock-test-focus-token-follows-client-removal ()
  "The focus-redirect restore never reaches a destroyed client.
Item 11: the token kept a raw pointer to the client that had the
keyboard.  ESC out of an embed, the embedded app exits, and
`gowl-return-focus-to-embed' focused freed memory.  gowl's token now
holds the client weakly; the restore takes a reference of its own
with `gowl_focus_token_dup_saved_client' and skips a destroyed one."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (let ((body (plist-get (cmacs-gowl-lock-tests--function
                          "cmacs/gowl/cmacs-gowl.c"
                          "Fgowl_return_focus_to_embed")
                         :body)))
    (should body)
    (should (string-match-p "gowl_focus_token_dup_saved_client" body))
    (should (string-match-p "gowl_client_is_destroyed (target)" body))
    (should (string-match-p "g_object_unref (target)" body))))

(ert-deftest cmacs-gowl-lock-test-destroyed-client-is-refused ()
  "A client wrapper that outlived its window is refused.
The wrapper keeps the GowlClient object; its wlroots state is gone.
Every DEFUN taking a client goes through `gowl_resolve_client' (or the
textfield copy), which signals `gowl-error' \"window is gone\".  Only
the three that merely ask -- info, pid, destroyed-p -- take the
non-refusing `gowl_resolve_client_for_query'."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (dolist (fn (cmacs-gowl-lock-tests--functions "cmacs/gowl/cmacs-gowl.c"))
    (when (and (plist-get fn :defun)
               (string-match-p "gowl_resolve_client_for_query"
                               (plist-get fn :body)))
      (ert-info ((plist-get fn :defun))
        (should (member (plist-get fn :defun)
                        '("gowl-client-info" "gowl-client-pid"
                          "gowl-client-destroyed-p"))))))
  (dolist (spec '(("cmacs/gowl/cmacs-gowl.c" "gowl_resolve_client")
                  ("cmacs/gowl/cmacs-gowl-textfield.c" "textfield_client")))
    (let ((body (plist-get (cmacs-gowl-lock-tests--function
                            (car spec) (cadr spec))
                           :body)))
      (ert-info ((cadr spec))
        (should body)
        (should (string-match-p "gowl_client_is_destroyed" body))))))

;;; Items 7 and 35: embed views

(ert-deftest cmacs-gowl-lock-test-embed-view-destroy-idle-is-cancelled ()
  "Freeing an embed view cancels its pending teardown idle.
Item 7: a client that exited by itself queued `destroy_idle', which
freed the view while the xwidget still pointed at it; killing the
buffer then freed it again, and a `gowl-embed-destroy-view' before the
idle ran made the idle free it a second time.  The view now records
the idle and the xwidget it belongs to, and the xwidget holds a
reference to its client and asks whether it is destroyed before
closing it."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (let ((free (plist-get (cmacs-gowl-lock-tests--function
                          "cmacs/gowl/cmacs-gowl.c" "gowl_embed_view_free")
                         :body))
        (on-destroy (plist-get (cmacs-gowl-lock-tests--function
                                "cmacs/gowl/cmacs-gowl.c"
                                "gowl_embed_view_on_surface_destroy")
                               :body))
        (idle (plist-get (cmacs-gowl-lock-tests--function
                          "cmacs/gowl/cmacs-gowl.c"
                          "gowl_embed_view_destroy_idle")
                         :body))
        (teardown (plist-get (cmacs-gowl-lock-tests--function
                              "cmacs/gowl/cmacs-gowl.c"
                              "cmacs_gowl_xwidget_teardown")
                             :body)))
    (should (string-match-p "destroy_idle_id = g_idle_add" on-destroy))
    (should (string-match-p "g_source_remove (view->destroy_idle_id)" free))
    (should (string-match-p "gowl_view = NULL" free))
    (should (string-match-p "gowl_view = NULL" idle))
    (when teardown
      (should (string-match-p "gowl_client_is_destroyed (c)" teardown))
      (should (string-match-p "g_object_unref (c)" teardown)))))

(ert-deftest cmacs-gowl-lock-test-embed-event-locks-before-the-surface ()
  "The embed input path locks before it looks up the client's surface.
Item 35: `gowl_embed_view_event' resolved the surface, then locked;
the app closing in between handed wlroots a freed surface."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (dolist (name '("gowl_embed_view_event" "cmacs_gowl_xwidget_keyboard_enter"
                  "cmacs_gowl_xwidget_keyboard_leave" "gowl_embed_view_capture"))
    (let* ((body (plist-get (cmacs-gowl-lock-tests--function
                             "cmacs/gowl/cmacs-gowl.c" name)
                            :body))
           (case-fold-search nil)
           (lock (and body (string-match cmacs-gowl-lock-tests--lock-rx body)
                      (match-beginning 0))))
      (ert-info (name)
        (should lock)
        (dolist (probe '("gowl_client_get_wlr_surface"
                         "gowl_compositor_get_wlr_seat"
                         "view->client == NULL"))
          (let ((at (string-search probe body)))
            (when at
              (should (> at lock)))))))))

;;; Item 37 and the transient check

(ert-deftest cmacs-gowl-lock-test-own-selection-is-not-read-over-wayland ()
  "Reading a selection this Emacs owns never waits on this thread.
Item 37: the owning client was GDK, on the thread blocked in the read:
three seconds, then nil, which the edit field restored over the
user's copy.  Both getters ask `cmacs_gowl_read_own_selection' first,
and it reads through `pgtk-get-selection-internal'."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (let ((helper (plist-get (cmacs-gowl-lock-tests--function
                            "cmacs/gowl/cmacs-gowl.c"
                            "cmacs_gowl_read_own_selection")
                           :body)))
    (should helper)
    (should (string-match-p "Fpgtk_get_selection_internal" helper))
    ;; The compositor names the owner, by kind; GDK's own record of
    ;; ownership (stale when gowl replaced the selection) is not asked.
    (should (string-match-p "gowl_seat_get_clipboard_owner (" helper))
    (should (string-match-p "gowl_seat_get_primary_owner (" helper))
    (should-not (string-match-p "gdk_selection_owner_get_for_display" helper))
    (dolist (name '("Fgowl_clipboard_get" "Fgowl_primary_selection_get"))
      (let ((body (plist-get (cmacs-gowl-lock-tests--function
                              "cmacs/gowl/cmacs-gowl.c" name)
                             :body)))
        (ert-info (name)
          (should body)
          (should (< (string-search "cmacs_gowl_read_own_selection" body)
                     (string-search "gowl_seat_read_selection_fd" body))))))))

(ert-deftest cmacs-gowl-lock-test-transient-p-without-compositor ()
  "`gowl-clipboard-transient-p' answers nil, not an error, when gowl is down.
The interprogram paste function calls it on every yank."
  (skip-unless (fboundp 'gowl-clipboard-transient-p))
  (skip-unless (not (gowl-running-p)))
  (should-not (gowl-clipboard-transient-p)))

;;; Recording: no wait in `gowl-record-stop'

(ert-deftest cmacs-gowl-lock-test-record-stop-finalizes-later ()
  "`gowl-record-stop' hands the encoder to the provider and returns.
The blocking finalize waited for ffmpeg to drain, up to ~13 s, with
Emacs frozen; `finalize_later' reaps it on the compositor's event loop
and the provider's `recording-finished' -- marshalled to Emacs's thread
as C data, never Lisp on the dispatch thread -- runs
`gowl-recording-finished-functions'."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (let ((stop (plist-get (cmacs-gowl-lock-tests--function
                          "cmacs/gowl/cmacs-gowl.c" "Fgowl_record_stop")
                         :body))
        (handler (plist-get (cmacs-gowl-lock-tests--function
                             "cmacs/gowl/cmacs-gowl.c"
                             "cmacs_gowl_on_recording_finished")
                            :body)))
    (should stop)
    (should (string-match-p "gowl_recording_provider_finalize_later" stop))
    (should-not (string-match-p "gowl_recording_provider_finalize (" stop))
    (should (string-match-p "cmacs_gowl_recording_watch" stop))
    (should handler)
    (should (string-match-p "cmacs_glib_invoke_on_main" handler))
    ;; Nothing Lisp on the compositor thread.
    (should-not (string-match-p
                 "\\_<\\(build_string\\|Fcons\\|list[0-9]\\|safe_call\\|intern\\)"
                 handler))))

;;; Items 41 and 42

(ert-deftest cmacs-gowl-lock-test-signalling-defuns-hold-no-g-auto ()
  "The recording DEFUNs free their GErrors and strings before signalling.
Item 41: `g_autoptr' and `g_autofree' run on scope exit, and a longjmp
is not a scope exit -- every signal leaked the error and its message."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (dolist (name '("Fgowl_start_recording" "Fgowl_drain_recording"
                  "Fgowl_stop_recording" "Fgowl_recording_status"
                  "Fgowl_record_start" "Fgowl_record_stop"
                  "Fgowl_enable_module"))
    (let ((body (plist-get (cmacs-gowl-lock-tests--function
                            "cmacs/gowl/cmacs-gowl.c" name)
                           :body)))
      (ert-info (name)
        (should body)
        (should-not (string-match-p "g_auto\\(ptr\\|free\\)" body))))))

(ert-deftest cmacs-gowl-lock-test-client-defuns-check-running ()
  "Client DEFUNs check the compositor runs before using a client.
Item 42: a wrapper kept across `gowl-stop' names a client of a
compositor that is gone."
  (skip-unless (cmacs-gowl-lock-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
  (dolist (name '("Fgowl_toggle_client_floating" "Fgowl_close_client"))
    (let ((body (plist-get (cmacs-gowl-lock-tests--function
                            "cmacs/gowl/cmacs-gowl.c" name)
                           :body)))
      (ert-info (name)
        (should body)
        (should (< (string-search "GOWL_CHECK_RUNNING" body)
                   (string-search "gowl_resolve_client" body)))))))

;;; Item A: no debugger under the gowl lock

(ert-deftest cmacs-gowl-lock-test-scoped-lock-inhibits-the-debugger ()
  "Every scoped gowl lock binds `inhibit-debugger' for its extent.
Emacs enters the debugger at the signal, before unwinding, so with
`debug-on-error' set an error inside a locked DEFUN opened a recursive
edit with the lock held: the compositor waited on the lock, and the
session froze under the debugger it could no longer draw.  The
Elisp-layout call, which runs under the lock, binds it too.  The
headless test checks it on a live compositor."
  (dolist (relative cmacs-gowl-lock-tests--glue-files)
    (let ((fn (cmacs-gowl-lock-tests--function relative
                                               "cmacs_gowl_lock_scoped")))
      (when fn
        (ert-info (relative)
          (should (string-match-p "specbind (Qinhibit_debugger, Qt)"
                                  (plist-get fn :body)))))))
  (let ((arrange (cmacs-gowl-lock-tests--function
                  "cmacs/gowl/cmacs-gowl.c" "cmacs_gowl_lisp_layout_arrange")))
    (should arrange)
    (should (string-match-p "specbind (Qinhibit_debugger, Qt)"
                            (plist-get arrange :body)))))

;;; Item B: no unlock without the password over RPC

(ert-deftest cmacs-gowl-lock-test-unlock-is-refused-over-rpc ()
  "Nothing reachable over RPC opens a locked session.
The D-Bus `Unlock' method, the emacsctl and cmacsctl verbs, bacon's
`GowlUnlock' and podomation's `unlock' all ran `cmacs_dispatch_gowl_unlock',
which unlocked with no password -- the hole gowl closed on its own
socket.  It now refuses outright and touches no compositor state.
`gowl-unlock' refuses in an RPC or agent context before it unlocks."
  (let ((dispatch (cmacs-gowl-lock-tests--function
                   "cmacs/glib/cmacs-eval-dispatch.c"
                   "cmacs_dispatch_gowl_unlock"))
        (defun (cmacs-gowl-lock-tests--function "cmacs/gowl/cmacs-gowl.c"
                                                "Fgowl_unlock")))
    (should dispatch)
    (should defun)
    (let ((body (plist-get dispatch :body)) (case-fold-search nil))
      (should-not (string-match-p "\\_<gowl_[a-z_]+ *(" body))
      (should (string-match-p "return NULL" body)))
    (let* ((body (plist-get defun :body))
           (check (string-search "cmacs_dispatch_asked_from_aside_p" body))
           (unlock (string-search "gowl_compositor_unlock_session" body)))
      (should check)
      (should unlock)
      (should (< check unlock)))))

;;; A real compositor: items 10, 39, 40, A and B

(defun cmacs-gowl-lock-tests--runtime-parent ()
  "The runtime directory a child's private one is made in, or nil."
  (let ((dir (getenv "XDG_RUNTIME_DIR")))
    (and dir (file-directory-p dir) dir)))

(defun cmacs-gowl-lock-tests--run-headless (form)
  "Evaluate FORM in a second cmacs on gowl's headless backend.
Return (STATUS . OUTPUT).  The environment is that of
`cmacs-gowl-tests--run-headless' (kept separate so this file loads on
its own): a private runtime, state and config directory, no parent
display, systemd off, pixman, fatal GLib criticals, and a timeout, so
a wedged lock fails the test instead of hanging the suite."
  (let* ((runtime (make-temp-file
                   (expand-file-name "cmacs-gowl-lock-"
                                     (cmacs-gowl-lock-tests--runtime-parent))
                   t))
         (default-directory (file-name-as-directory runtime))
         (emacs (expand-file-name invocation-name invocation-directory))
         (timeout (executable-find "timeout"))
         (process-environment
          (append (list "WAYLAND_DISPLAY" "WAYLAND_SOCKET" "DISPLAY"
                        "GOWL_DISABLE_SYSTEMD=1"
                        (concat "XDG_RUNTIME_DIR=" runtime)
                        (concat "XDG_CONFIG_HOME=" runtime)
                        (concat "XDG_STATE_HOME="
                                (expand-file-name "state" runtime))
                        "WLR_BACKENDS=headless"
                        "WLR_HEADLESS_OUTPUTS=1"
                        "WLR_RENDERER=pixman"
                        "G_DEBUG=fatal-criticals")
                  process-environment)))
    (unwind-protect
        (with-temp-buffer
          (let ((status (apply #'call-process (or timeout emacs) nil t nil
                               (append (and timeout (list "120" emacs))
                                       (list "--batch" "-Q"
                                             ;; Kept out of ~/.emacs.d: with XDG_CONFIG_HOME moved
                                             ;; and HOME not, that is where the child would make
                                             ;; its eln-cache, and the directory then hides the
                                             ;; person's ~/.config/emacs from every later Emacs.
                                             (concat "--init-directory="
                                                     (expand-file-name "emacs.d" runtime))
                                             "--eval"
                                             "(setq backtrace-on-error-noninteractive nil)"
                                             "--eval" (prin1-to-string form))))))
            (cons status (buffer-string))))
      (delete-directory runtime t))))

(defconst cmacs-gowl-lock-tests--headless-form
  '(let ((called 0) (refused nil))
     (unless (gowl-start)
       (error "`gowl-start' failed"))
     ;; Item 40: attaching to a running compositor is not an error and
     ;; starts nothing twice.
     (unless (eq (gowl-start) t)
       (error "A second `gowl-start' did not return t"))
     ;; Item 10: this signalled inside a plain lock and left it held.
     ;; If it still did, the `gowl-list-layouts' below -- and the join
     ;; in the final `gowl-stop' -- would hang until the timeout.
     (dotimes (_ 3)
       (condition-case nil
           (progn (gowl-set-layout "tile" "DP-1")
                  (error "`gowl-set-layout' accepted a string monitor"))
         (error nil)))
     (unless (member "tile" (gowl-list-layouts))
       (error "No tile layout after the signals"))
     ;; The transient check, on an ordinary (empty) clipboard.
     (when (gowl-clipboard-transient-p)
       (error "An empty clipboard reads as transient"))
     ;; Item 39: `gowl-stop' from inside an Elisp layout refuses rather
     ;; than joining a thread that waits on the lock we hold.
     (gowl-register-layout
      "cmacs-lock-test" "L"
      (lambda (_monitor _area _clients)
        (setq called (1+ called))
        (condition-case err
            (gowl-stop)
          (error (setq refused err)))
        nil))
     (gowl-set-layout "cmacs-lock-test")
     (gowl-arrange)
     (when (zerop called)
       (error "The Elisp layout was never called"))
     (unless refused
       (error "`gowl-stop' inside a layout did not refuse"))
     (unless (gowl-running-p)
       (error "`gowl-stop' inside a layout stopped the compositor"))
     (gowl-set-layout "tile")
     (gowl-unregister-layout "cmacs-lock-test")
     ;; Item A: no debugger while the gowl lock is held.  The debugger
     ;; is replaced by one that records the call and returns, so the
     ;; signal goes on to the `condition-case'.  The control first:
     ;; outside the lock it IS entered, or the check below proves
     ;; nothing.
     (let* ((entered nil)
            (debugger (lambda (&rest _) (setq entered t) nil))
            (debug-on-error t)
            (debug-on-signal t))
       ;; Emacs enters the debugger once per input event; a batch run
       ;; has none, so the marker is reset before each attempt.
       (setq internal-when-entered-debugger -1)
       (condition-case nil (error "control") (error nil))
       (unless entered
         (error "The test debugger was not entered outside the lock"))
       (setq entered nil)
       (setq internal-when-entered-debugger -1)
       (condition-case nil (gowl-set-mfact 2.0) (error nil))
       (when entered
         (error "The debugger was entered with the gowl lock held")))
     ;; Item B: no unlock from an RPC or agent context, which
     ;; `inhibit-interaction' marks; the user's own call still works.
     (condition-case nil
         (let ((inhibit-interaction t))
           (gowl-unlock)
           (error "`gowl-unlock' ran with `inhibit-interaction' bound"))
       (gowl-error nil))
     (unless (eq (gowl-unlock) t)
       (error "`gowl-unlock' refused the user's own call"))
     (gowl-stop)
     (when (gowl-running-p)
       (error "Still running after `gowl-stop'"))
     (princ "cmacs-gowl-lock-headless: ok\n"))
  "What `cmacs-gowl-lock-test-headless' runs in a child cmacs.")

(ert-deftest cmacs-gowl-lock-test-headless ()
  "A live compositor survives the hunt's lock bugs.
Runs in a second cmacs on gowl's headless backend (see
`cmacs-gowl-tests--run-headless' for the environment): a signal from
the old plain lock in `gowl-set-layout', `gowl-start' twice, and
`gowl-stop' from inside an Elisp layout.  A lock left held would hang
the child until its timeout."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-lock-tests--runtime-parent))
  (let* ((result (cmacs-gowl-lock-tests--run-headless
                  cmacs-gowl-lock-tests--headless-form))
         (status (car result))
         (output (cdr result)))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should (string-search "cmacs-gowl-lock-headless: ok" output)))))

;;; Item 37, end to end: the rig

(declare-function cmacs-rig-available-p "cmacs-rig" ())
(declare-function cmacs-rig-start "cmacs-rig" (&rest args))
(declare-function cmacs-rig-stop "cmacs-rig" (rig))
(declare-function cmacs-rig-eval "cmacs-rig" (rig form &optional timeout))

(declare-function cmacs-rig-client-environment "cmacs-rig" (rig))
(declare-function cmacs-rig-base "cmacs-rig" (rig))
(declare-function cmacs-rig-wait-for "cmacs-rig" (rig form &optional seconds))
(declare-function cmacs-rig-do "cmacs-rig" (rig form &optional seconds))

(defun cmacs-gowl-lock-tests--timed-get (rig getter)
  "Call GETTER (a symbol) in RIG; return (VALUE SECONDS)."
  (cmacs-rig-eval rig `(let* ((start (float-time))
                              (value (,getter)))
                         (list value (- (float-time) start)))))

(ert-deftest cmacs-gowl-lock-test-rig-selection-owners ()
  "Every kind of selection owner is read correctly and without a stall.
Item 37 needs a real pgtk frame on gowl's own socket, which only the
rig has (a private headless `cmacs --gowl'; see test/cmacs/cmacs-rig.el,
run with CMACS_RIG=1 like `just test-rig').  gowl names the owner
\(gowl_seat_get_clipboard_owner), and for each kind, clipboard and
primary alike:

  none           nil, nothing read;
  this Emacs     read through pgtk -- over Wayland it waits on this
                 very thread: three seconds, then nil;
  gowl itself    (`gowl-clipboard-set') read over Wayland: gowl's own
                 source answers on the compositor side, whole even
                 when longer than a pipe holds;
  another client (wl-copy) read over Wayland.

Each read must return the text in well under a second."
  (skip-unless (getenv "CMACS_RIG"))
  (skip-unless (require 'cmacs-rig nil t))
  (skip-unless (null (cmacs-rig-available-p)))
  (let ((rig (cmacs-rig-start)))
    (unwind-protect
        (pcase-dolist (`(,getter ,setter ,gowl-setter ,wl-flags)
                       '((gowl-clipboard-get CLIPBOARD gowl-clipboard-set ())
                         (gowl-primary-selection-get PRIMARY
                          gowl-primary-selection-set ("--primary"))))
          (ert-info ((symbol-name getter))
            ;; None: a fresh session has no primary selection; the
            ;; clipboard may have one from startup, so only primary
            ;; is checked for nil.
            (when (eq setter 'PRIMARY)
              (let ((r (cmacs-gowl-lock-tests--timed-get rig getter)))
                (should (null (car r)))
                (should (< (cadr r) 1.0))))
            ;; This Emacs.
            (cmacs-rig-eval rig `(gui-set-selection ',setter "own-text"))
            (let ((r (cmacs-gowl-lock-tests--timed-get rig getter)))
              (should (equal (car r) "own-text"))
              (should (< (cadr r) 1.0)))
            ;; gowl's own source.
            (cmacs-rig-eval rig `(,gowl-setter "gowl-text"))
            (let ((r (cmacs-gowl-lock-tests--timed-get rig getter)))
              (should (equal (car r) "gowl-text"))
              (should (< (cadr r) 1.0)))
            ;; gowl's own source, longer than a pipe holds: it came
            ;; back cut at 8192 characters while gowl's text source
            ;; wrote the whole string inside its send callback.  The
            ;; text is built and compared inside the rig, so only its
            ;; length and hash cross the wire.
            (should
             (equal
              (cmacs-rig-eval
               rig
               `(let* ((text (mapconcat
                              (lambda (i) (format "%05d|" i))
                              (number-sequence 0 16665) ""))
                       (_ (,gowl-setter text))
                       (got (,getter)))
                  (list (length text) (length got)
                        (equal (secure-hash 'sha1 text)
                               (and got (secure-hash 'sha1 got))))))
              '(99996 99996 t)))
            ;; Another client.  wl-copy forks and serves until the
            ;; selection is replaced; the rig stops it with the rest.
            (when (executable-find "wl-copy")
              (let ((process-environment (cmacs-rig-client-environment rig))
                    ;; The rig's HOME is its own; a `~' directory here
                    ;; would not exist under it.
                    (default-directory (cmacs-rig-base rig)))
                (apply #'call-process "wl-copy" nil nil nil
                       (append wl-flags '("other-text"))))
              (cmacs-rig-wait-for
               rig `(equal (,getter) "other-text") 10)
              (let ((r (cmacs-gowl-lock-tests--timed-get rig getter)))
                (should (equal (car r) "other-text"))
                (should (< (cadr r) 1.0))))))
      (cmacs-rig-stop rig))))

(ert-deftest cmacs-gowl-lock-test-rig-record-stop-does-not-wait ()
  "`gowl-record-stop' returns at once; the hook reports the finished file.
With an encoder that takes two seconds to finish after its input ends
\(a script standing in for ffmpeg, as gowl's own recording tests do),
the stop returns in well under that, and
`gowl-recording-finished-functions' then runs with the plist.
`cmacs-gowl-record-stop-and-wait' returns that plist itself."
  (skip-unless (getenv "CMACS_RIG"))
  (skip-unless (require 'cmacs-rig nil t))
  (skip-unless (null (cmacs-rig-available-p)))
  (let ((rig (cmacs-rig-start)))
    (unwind-protect
        (let* ((base (cmacs-rig-base rig))
               (ffmpeg (expand-file-name "fake-ffmpeg" base))
               (out1 (expand-file-name "rec1.mp4" base))
               (out2 (expand-file-name "rec2.mp4" base)))
          (with-temp-file ffmpeg
            (insert "#!/bin/sh\ncat >/dev/null\nsleep 2\nexit 0\n"))
          (set-file-modes ffmpeg #o755)
          (cmacs-rig-eval
           rig `(progn
                  (gowl-enable-module "recording")
                  (gowl-configure-module "recording"
                                         '(("ffmpeg-path" . ,ffmpeg)))
                  (defvar cmacs-gowl-lock-tests--done nil)
                  (setq cmacs-gowl-lock-tests--done nil)
                  (add-hook 'gowl-recording-finished-functions
                            (lambda (info)
                              (push info cmacs-gowl-lock-tests--done)))
                  t))
          ;; Stop returns before the encoder is done.
          (should (equal (cmacs-rig-eval
                          rig `(gowl-record-start 'desktop ,out1))
                         out1))
          (sleep-for 1)
          (let ((r (cmacs-rig-eval
                    rig '(let* ((start (float-time))
                                (path (gowl-record-stop)))
                           (list path (- (float-time) start))))))
            (should (equal (car r) out1))
            (should (< (cadr r) 1.0)))
          (let ((info (car (cmacs-rig-wait-for
                            rig 'cmacs-gowl-lock-tests--done 20))))
            (should (equal (plist-get info :path) out1))
            (should (eq (plist-get info :success) t))
            (should (eql (plist-get info :status) 0))
            (should (integerp (plist-get info :frames-dropped))))
          ;; And the waiting helper, run as a command would be.
          (cmacs-rig-eval rig `(gowl-record-start 'desktop ,out2))
          (sleep-for 1)
          (let ((info (cmacs-rig-do
                       rig '(cmacs-gowl-record-stop-and-wait 20) 30)))
            (should (equal (plist-get info :path) out2))
            (should (eq (plist-get info :success) t))))
      (cmacs-rig-stop rig))))

(declare-function cmacs-rig-spawn-field "cmacs-rig" (rig &rest keys))
(declare-function cmacs-rig-close-client "cmacs-rig" (rig id))

(ert-deftest cmacs-gowl-lock-test-rig-gone-window-is-refused ()
  "A client wrapper kept past its window's end is refused, not used.
In the rig: hold a wrapper of a real window, close the window, then
hand the wrapper back.  `gowl-close-client' signals `gowl-error'
\"window is gone\" (gowl_client_is_destroyed) instead of reaching the
freed toplevel; the questions still answer, saying it is destroyed,
so a `client-removed' hook can tell which window went."
  (skip-unless (getenv "CMACS_RIG"))
  (skip-unless (require 'cmacs-rig nil t))
  (skip-unless (null (cmacs-rig-available-p)))
  (let ((rig (cmacs-rig-start)))
    (unwind-protect
        (let* ((field (cmacs-rig-spawn-field rig :title "gone-window"))
               (id (plist-get field :id)))
          (should id)
          (should
           (cmacs-rig-eval
            rig `(progn
                   (defvar cmacs-gowl-lock-tests--held nil)
                   (setq cmacs-gowl-lock-tests--held
                         (cl-find-if
                          (lambda (c)
                            (eql ,id (alist-get 'id (gowl-client-info c))))
                          (gowl-list-clients)))
                   (and cmacs-gowl-lock-tests--held t))))
          (cmacs-rig-close-client rig id)
          (should
           (equal (cmacs-rig-eval
                   rig '(list
                         (condition-case err
                             (progn (gowl-close-client
                                     cmacs-gowl-lock-tests--held)
                                    'used)
                           (gowl-error (cadr err)))
                         (gowl-client-destroyed-p
                          cmacs-gowl-lock-tests--held)
                         (alist-get 'destroyed
                                    (gowl-client-info
                                     cmacs-gowl-lock-tests--held))))
                  '("window is gone" t t))))
      (cmacs-rig-stop rig))))

(ert-deftest cmacs-gowl-lock-test-rpc-lock-takes-the-real-path ()
  "The RPC lock goes through `cmacs_gowl_lock_session', never the bare flag.
`gowl_compositor_set_locked' is a lock handler's hook: called directly
it started no lock program and told no handler, so D-Bus `Lock' (or
`emacsctl compositor lock', bacon, podomation) sealed the screen with
no password prompt and no way back in."
  ;; Through the file's helper: `load-file-name' is nil while a test
  ;; runs, and so is `locate-library' when test/cmacs is not on the
  ;; load path, which made this an error rather than a check.
  (let ((src (cmacs-gowl-lock-tests--source-file
              "cmacs/glib/cmacs-eval-dispatch.c")))
    (skip-unless src)
    (with-temp-buffer
      (insert-file-contents src)
      (should (re-search-forward "^cmacs_dispatch_gowl_lock (" nil t))
      (let ((body (buffer-substring (point)
                                    (save-excursion
                                      (re-search-forward "^}" nil t)))))
        (should (string-match-p "cmacs_gowl_lock_session" body))
        (should-not (string-match-p "gowl_compositor_set_locked" body))))))

(provide 'cmacs-gowl-lock-tests)

;;; cmacs-gowl-lock-tests.el ends here
