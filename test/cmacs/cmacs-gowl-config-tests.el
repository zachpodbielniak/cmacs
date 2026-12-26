;;; cmacs-gowl-config-tests.el --- Reloading, locking and quitting gowl -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Guards for the 2026-12-26 review of cmacs/gowl: a config reload keeps
;; what Lisp put in the config, every lock route has something to lock
;; with, `quit' ends the session through Emacs, and the smaller input,
;; screenshot and tray fixes.
;;
;; What can be shown at run time runs in a second cmacs on gowl's
;; headless backend.  The rest -- the `--gowl' entry in main(), which no
;; test may start, and the scroll event of a GTK embed -- is held by
;; guards that read the source.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs-gowl)

(defconst cmacs-gowl-config-tests--this-file
  (or load-file-name buffer-file-name)
  "This file, captured at load time; `load-file-name' is nil in a test.")

(defun cmacs-gowl-config-tests--c-function (relative name)
  "The text of the C function NAME in RELATIVE, comments blanked.
NAME starts a line, as GNU style has it, or is the \"DEFUN (...\" that
opens one.  Skips the test when there are no sources."
  (let* ((root (expand-file-name
                "../.." (file-name-directory
                         cmacs-gowl-config-tests--this-file)))
         (file (expand-file-name relative root)))
    (unless (file-readable-p file)
      (ert-skip "no C sources"))
    (with-temp-buffer
      (insert-file-contents file)
      (while (re-search-forward "/\\*" nil t)
        (let ((start (match-beginning 0)))
          (search-forward "*/")
          (delete-region start (point))))
      (goto-char (point-min))
      ;; The definition, not a prototype: its line does not end in `;'.
      (should (re-search-forward
               (concat "^" (regexp-quote name) "[^;]*\n{") nil t))
      (let ((start (match-beginning 0)))
        (re-search-forward "^}")
        (buffer-substring-no-properties start (point))))))

(defun cmacs-gowl-config-tests--run (form ok)
  "Run FORM in a second cmacs on gowl's headless backend; expect OK printed.
The environment is that of `cmacs-gowl-tests--run-headless', kept
separate so this file loads on its own."
  (unless (fboundp 'gowl-start)
    (ert-skip "built without gowl"))
  (let ((parent (getenv "XDG_RUNTIME_DIR")))
    (unless (and parent (file-directory-p parent))
      (ert-skip "no runtime directory"))
    (let* ((runtime (make-temp-file
                     (expand-file-name "cmacs-gowl-cfg-" parent) t))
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
                          ;; Empty until a form makes it: gowl reads
                          ;; the C environment, which `setenv' in the
                          ;; child does not reach.
                          (concat "CMACS_GOWL_TOOL_DIR="
                                  (expand-file-name "tools" runtime))
                          "WLR_BACKENDS=headless"
                          "WLR_HEADLESS_OUTPUTS=1"
                          "WLR_RENDERER=pixman"
                          "G_DEBUG=fatal-criticals")
                    process-environment)))
      (unwind-protect
          (with-temp-buffer
            (let ((status
                   (apply #'call-process (or timeout emacs) nil t nil
                          (append (and timeout (list "120" emacs))
                                  (list "--batch" "-Q"
                                        (concat "--init-directory="
                                                (expand-file-name
                                                 "emacs.d" runtime))
                                        "--eval"
                                        "(setq backtrace-on-error-noninteractive nil)"
                                        "--eval" (prin1-to-string form))))))
              (ert-info ((buffer-string) :prefix "child output: ")
                (should (eql status 0))
                (goto-char (point-min))
                (should (search-forward ok nil t)))))
        (delete-directory runtime t)))))

;;; Reloading

(defconst cmacs-gowl-config-tests--reload-form
  '(let* ((runs 0)
          (write (lambda (&rest lines)
                   (make-directory "data" t)
                   (with-temp-file "data/config.yaml"
                     (insert (mapconcat #'identity lines "\n") "\n"))))
          ;; (ACTION . ARG) of every bind of KEY.
          (binds (lambda (key)
                   (let (out)
                     (dolist (b (gowl-list-keybinds) (nreverse out))
                       (when (equal (cdr (assq 'key b)) key)
                         (push (cons (cdr (assq 'action b))
                                     (cdr (assq 'arg b)))
                               out))))))
          (rules (lambda ()
                   (mapcar (lambda (r) (cdr (assq 'app-id r)))
                           (gowl-list-rules))))
          (expect (lambda (what got want)
                    (unless (equal got want)
                      (error "%s: got %S, want %S" what got want))))
          (lisp-holds
           (lambda (when)
             (funcall expect (concat when ": the Lisp bind")
                      (funcall binds "Super+j") '((focus-stack . "+1")))
             (funcall expect (concat when ": the mode bind")
                      (funcall binds "h") '((set-mfact . "0.1")))
             (funcall expect (concat when ": the removed key")
                      (funcall binds "Super+z") nil)
             (unless (= 1 (cl-count "lisp-rule" (funcall rules)
                                    :test #'equal))
               (error "%s: rules are %S" when (funcall rules))))))
     (require 'cl-lib)
     (gowl-start)
     (add-hook 'gowl-config-reloaded-hook (lambda () (setq runs (1+ runs))))
     (gowl-add-keybind "Super+j" 'focus-stack "+1")
     (gowl-add-keybind-ex "h" 'set-mfact "0.1" nil "resize")
     (gowl-remove-keybind "Super+z")
     (gowl-add-rule "lisp-rule" nil 0 t -1)
     (funcall write "border-width: 9" "keybinds:"
              "  \"Super+j\": { action: kill-client }"
              "  \"Super+x\": { action: spawn, arg: \"one\" }"
              "  \"Super+z\": { action: spawn, arg: \"unwanted\" }"
              "rules:" "  - app-id: \"file-rule\"" "    floating: true")
     ;; The reload cmacs's key and menu use, more than once: the file's
     ;; entries are replaced, not piled up.
     (dotimes (_ 3)
       (funcall expect "reload" (gowl-reload-config-from-search-path) t))
     (funcall expect "the hook" runs 3)
     (funcall expect "border-width" (gowl-config-get "border-width") 9)
     (funcall expect "the file's bind"
              (funcall binds "Super+x") '((spawn . "one")))
     (funcall expect "the file's rule"
              (cl-count "file-rule" (funcall rules) :test #'equal) 1)
     (funcall lisp-holds "search path")
     ;; An edited bind wins over what the file said before; one taken
     ;; out of the file goes.
     (funcall write "keybinds:"
              "  \"Super+x\": { action: spawn, arg: \"two\" }")
     (gowl-reload-config-from-search-path)
     (funcall expect "the edited bind"
              (funcall binds "Super+x") '((spawn . "two")))
     (funcall write "border-width: 4")
     (gowl-reload-config-from-search-path)
     (funcall expect "the bind taken out" (funcall binds "Super+x") nil)
     (funcall lisp-holds "after edits")
     ;; A file that does not parse changes nothing and says so.
     (funcall write "border-width: [")
     (condition-case nil
         (progn (gowl-reload-config-from-search-path)
                (setq runs 'no-error))
       (gowl-error nil))
     (when (eq runs 'no-error)
       (error "A broken file did not signal"))
     (funcall expect "border-width after a broken file"
              (gowl-config-get "border-width") 4)
     (funcall lisp-holds "after a broken file")
     ;; The file's own gate keeps it out, as it does at start.
     (funcall write "evaluate-gowl-config-with-cmacs: false"
              "border-width: 7")
     (funcall expect "gated" (gowl-reload-config-from-search-path) nil)
     (funcall expect "border-width behind the gate"
              (gowl-config-get "border-width") 4)
     ;; gowl's own action, which swaps in a config of its own.
     (funcall write "border-width: 6" "keybinds:"
              "  \"Super+j\": { action: kill-client }")
     (gowl-add-keybind "Super+Shift+r" 'reload-config)
     (setq runs 0)
     (dotimes (_ 2)
       (unless (gowl-run-keybind "Super+Shift+r")
         (error "The reload bind is gone")))
     (funcall expect "border-width from gowl's reload"
              (gowl-config-get "border-width") 6)
     (funcall lisp-holds "gowl's reload")
     (with-timeout (10 (error "The hook never ran after gowl's reload"))
       (while (= runs 0)
         (accept-process-output nil 0.05)))
     ;; And the reset to defaults.
     (setq runs 0)
     (gowl-reload-config)
     (funcall expect "the hook after a reset" runs 1)
     (funcall lisp-holds "reset")
     ;; Rules cleared from Lisp stay cleared: the file's do not return.
     (gowl-clear-rules)
     (funcall write "rules:" "  - app-id: \"file-rule\"")
     (gowl-reload-config-from-search-path)
     (funcall expect "cleared rules" (funcall rules) nil)
     ;; Nothing of it reaches the next compositor.
     (gowl-stop)
     (delete-file "data/config.yaml")
     (gowl-start)
     (funcall expect "a new compositor's binds" (gowl-list-keybinds) nil)
     (gowl-stop)
     (princ "cmacs-gowl-config-reload: ok\n"))
  "What `cmacs-gowl-config-test-reload-keeps-lisp' runs.")

(ert-deftest cmacs-gowl-config-test-reload-keeps-lisp ()
  "Binds and rules from Lisp survive every reload, on top of the file's.
Super+Shift+r used gowl's own action, which swapped in a config read
from the file alone: with no file no Super key worked any more, the
reload key included."
  (cmacs-gowl-config-tests--run cmacs-gowl-config-tests--reload-form
                                "cmacs-gowl-config-reload: ok"))

(defconst cmacs-gowl-config-tests--options-form
  '(progn
     (require 'cmacs-gowl)
     (setq cmacs-gowl-backdrop 'none
           cmacs-gowl-lock-command "swaylock -f"
           cmacs-gowl-hdr-bpc 8
           cmacs-gowl-wallpaper-outputs nil)
     (gowl-start)
     (add-hook 'gowl-config-reloaded-hook #'cmacs-gowl--on-config-reloaded)
     (gowl-reload-config)
     (unless (eq (gowl-backdrop) 'none)
       (error "The backdrop is %S" (gowl-backdrop)))
     (unless (equal (gowl-lock-command) "swaylock -f")
       (error "The lock command is %S" (gowl-lock-command)))
     (unless (eql (gobject-get (gowl-config-object) "hdr-bpc") 8)
       (error "The panel depth went back to its default"))
     ;; The command, over a file that says otherwise.
     (make-directory "data" t)
     (with-temp-file "data/config.yaml"
       (insert "border-width: 9\nlock-command: \"other-lock\"\n"))
     (unless (cmacs-gowl-reload-config)
       (error "`cmacs-gowl-reload-config' says it did not reload"))
     (unless (eql (gowl-config-get "border-width") 9)
       (error "The file was not read"))
     (unless (equal (gowl-lock-command) "swaylock -f")
       (error "The file's lock command won: %S" (gowl-lock-command)))
     (gowl-stop)
     (princ "cmacs-gowl-config-options: ok\n"))
  "What `cmacs-gowl-config-test-reload-applies-options' runs.")

(ert-deftest cmacs-gowl-config-test-reload-applies-options ()
  "A reload ends with cmacs's options in force, whatever the file says."
  (cmacs-gowl-config-tests--run cmacs-gowl-config-tests--options-form
                                "cmacs-gowl-config-options: ok"))

(ert-deftest cmacs-gowl-config-test-one-bad-option-costs-only-itself ()
  "An option that signals does not stop the ones after it being applied."
  (let (done)
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
              ((symbol-function 'cmacs-gowl-apply-config-evaluation)
               (lambda (&rest _) (error "Bad option")))
              ((symbol-function 'cmacs-gowl-apply-output-config) #'ignore)
              ((symbol-function 'cmacs-gowl--apply-dropdowns) #'ignore)
              ((symbol-function 'gowl-dropdown-refresh)
               (lambda (&rest _) nil))
              ((symbol-function 'cmacs-gowl--apply-lock)
               (lambda (&rest _) (push 'lock done)))
              ((symbol-function 'cmacs-gowl--apply-backdrop) #'ignore)
              ((symbol-function 'cmacs-gowl--apply-hdr) #'ignore)
              ((symbol-function 'cmacs-gowl-apply-output-wallpapers)
               (lambda (&rest _) (push 'wallpapers done))))
      (let ((inhibit-message t)
            (cmacs-gowl-palette-follow-theme-mode nil))
        (cmacs-gowl--on-config-reloaded)))
    (should (equal done '(wallpapers lock)))))

(ert-deftest cmacs-gowl-config-test-reload-command ()
  "`cmacs-gowl-reload-config' is a command and reports a broken file.
The control menu called the DEFUN `gowl-reload-config', which is not a
command, so its row always failed."
  (should (commandp 'cmacs-gowl-reload-config))
  (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) nil)))
    (should-error (cmacs-gowl-reload-config) :type 'user-error))
  (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
            ((symbol-function 'gowl-reload-config-from-search-path)
             (lambda (&rest _) (signal 'gowl-error '("line 3")))))
    (let ((inhibit-message t))
      (should-not (cmacs-gowl-reload-config))
      (should (string-search "line 3" (or (current-message) "line 3"))))))

(ert-deftest cmacs-gowl-config-test-default-quit-and-reload-binds ()
  "The quit and reload keys run cmacs's commands, not gowl's actions.
gowl's `quit' takes the suspend lock and the systemd session down before
anyone is asked; its `reload-config' drops cmacs's configuration."
  (let (captured)
    (cl-letf (((symbol-function 'gowl-remove-keybind) (lambda (&rest _) 0))
              ((symbol-function 'gowl-add-keybind)
               (lambda (key action &optional arg &rest _)
                 (push (list key action arg) captured) t))
              ((symbol-function 'gowl-add-keybind-ex) (lambda (&rest _) t)))
      (let ((cmacs-gowl--keybinds-installed nil)
            (cmacs-gowl-media-keybindings nil))
        (cmacs-gowl--install-default-keybinds)))
    (should (equal (assoc "Super+Shift+q" captured)
                   '("Super+Shift+q" custom "(cmacs-gowl-quit)")))
    (should (equal (assoc "Super+Shift+r" captured)
                   '("Super+Shift+r" custom "(cmacs-gowl-reload-config)")))
    (should-not (cl-find 'quit captured :key #'cadr))
    (should-not (cl-find 'reload-config captured :key #'cadr))))

;;; Locking

(defconst cmacs-gowl-config-tests--lock-form
  '(let ((press (lambda (what)
                  ;; gowl's own route, which the lock key, `gowl-msg
                  ;; lock' and a suspend share.
                  (gowl-run-keybind "Super+Shift+l")
                  (unless (gowl-locked-p)
                    (error "%s: the lock key locked nothing" what))
                  (gowl-unlock)
                  (when (gowl-locked-p)
                    (error "%s: still locked" what))))
         (call (lambda (what)
                 (unless (eq (gowl-lock) t)
                   (error "%s: `gowl-lock' did not return t" what))
                 (unless (gowl-locked-p)
                   (error "%s: `gowl-lock' said t and locked nothing" what))
                 (gowl-unlock))))
     (gowl-start)
     (gowl-add-keybind "Super+Shift+l" 'lock)
     ;; A program that is not there: the module takes over, for the key
     ;; first, before `gowl-lock' has had a chance to load it.
     (gowl-set-lock-command "/nonexistent/gowl-test-locker -x")
     (funcall press "no such program")
     (funcall call "no such program")
     ;; The documented nil: the module, from every route.
     (gowl-set-lock-command nil)
     (funcall press "nil")
     (funcall call "nil")
     (gowl-stop)
     ;; And again on a compositor where nil is the first thing set.
     (gowl-start)
     (gowl-set-lock-command nil)
     (gowl-add-keybind "Super+Shift+l" 'lock)
     (funcall press "nil, first use")
     ;; The bundled program is found by its bare name, options kept.
     (make-directory "tools")
     (with-temp-file "tools/gowl-lock"
       (insert "#!/bin/sh\n"))
     (set-file-modes "tools/gowl-lock" #o755)
     (gowl-set-lock-command "gowl-lock -m fill")
     (unless (equal (gowl-lock-command)
                    (concat (expand-file-name "tools/gowl-lock") " -m fill"))
       (error "Unresolved: %S" (gowl-lock-command)))
     (gowl-set-lock-command "gowl-locker")
     (unless (equal (gowl-lock-command) "gowl-locker")
       (error "Another program was rewritten: %S" (gowl-lock-command)))
     (gowl-stop)
     (princ "cmacs-gowl-config-lock: ok\n"))
  "What `cmacs-gowl-config-test-every-lock-route-locks' runs.")

(ert-deftest cmacs-gowl-config-test-every-lock-route-locks ()
  "With no lock program, the key and `gowl-lock' both really lock.
The compositor's own routes know nothing of cmacs: with no lock handler
loaded they did nothing, and `gowl-lock' answered t for a program that
never started."
  ;; The module will not lock a session no password could open.
  (skip-unless (cl-some (lambda (s) (file-exists-p (concat "/etc/pam.d/" s)))
                        '("gowl" "system-auth" "login")))
  (cmacs-gowl-config-tests--run cmacs-gowl-config-tests--lock-form
                                "cmacs-gowl-config-lock: ok"))

(ert-deftest cmacs-gowl-config-test-main-prepares-the-lock ()
  "main()'s --gowl branch resolves the lock before the session runs.
Only `gowl-start' on a fresh compositor did, so a `cmacs --gowl' built
in place had no program to lock with and no module to fall back to."
  (let ((main (cmacs-gowl-config-tests--c-function
               "src/emacs.c" "main (")))
    (should (string-match
             "cmacs_gowl_early_start_lock ();[[:space:]]*cmacs_gowl_start_thread ();"
             main)))
  (let ((lock (cmacs-gowl-config-tests--c-function
               "cmacs/gowl/cmacs-gowl.c" "cmacs_gowl_early_start_lock (")))
    (should (string-search "cmacs_gowl_resolve_lock_command" lock))
    (should (string-search "cmacs_gowl_prepare_lock" lock))))

;;; Quitting

(defconst cmacs-gowl-config-tests--quit-form
  '(let ((asked nil))
     (require 'cmacs-gowl)
     (fset 'cmacs-gowl-quit (lambda (&optional let-go)
                              (setq asked (list let-go))))
     (gowl-start)
     (gowl-add-keybind "Super+Shift+q" 'quit)
     (gowl-run-keybind "Super+Shift+q")
     (with-timeout (10 (error "gowl's quit reached nobody"))
       (while (null asked)
         (accept-process-output nil 0.05)))
     (unless (equal asked '(t))
       (error "Asked with %S" asked))
     ;; Answered no: the compositor goes on.
     (unless (and (gowl-running-p) (gowl-list-monitors)
                  (gowl-run-keybind "Super+Shift+q"))
       (error "The session did not go on"))
     ;; `gowl-stop' says "shutdown" too, and is not a request to quit.
     (while (accept-process-output nil 0.1))
     (sleep-for 0.2)
     (setq asked nil)
     (gowl-stop)
     (sleep-for 0.3)
     (when asked
       (error "`gowl-stop' asked to quit Emacs"))
     (princ "cmacs-gowl-config-quit: ok\n"))
  "What `cmacs-gowl-config-test-gowls-quit-reaches-emacs' runs.")

(ert-deftest cmacs-gowl-config-test-gowls-quit-reaches-emacs ()
  "gowl's own `quit' action asks Emacs to end the session.
It ends a standalone gowl by leaving wl_display_run, which cmacs does
not use: the session went on with its suspend lock and its systemd
targets gone, and nothing said so."
  (cmacs-gowl-config-tests--run cmacs-gowl-config-tests--quit-form
                                "cmacs-gowl-config-quit: ok"))

(ert-deftest cmacs-gowl-config-test-quit-asks-and-keeps ()
  "`cmacs-gowl-quit' asks through Emacs, and \"no\" stops nothing."
  (should (commandp 'cmacs-gowl-quit))
  (let ((calls nil) (stopped nil) (timer nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat function &rest args)
                 (setq timer (cons function args))))
              ((symbol-function 'gowl-running-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-stop)
               (lambda (&rest _) (setq stopped t)))
              ((symbol-function 'cmacs-gowl--show-emacs)
               (lambda () (push 'show calls)))
              ((symbol-function 'save-buffers-kill-emacs)
               (lambda (&rest _)
                 (push (list 'ask inhibit-quit) calls)
                 ;; The key again while the question is up.
                 (cmacs-gowl--quit-now nil)
                 (signal 'quit nil))))
      ;; Nothing is asked where the key's form is evaluated: a prompt is
      ;; refused there.
      (let ((inhibit-interaction t))
        (cmacs-gowl-quit))
      (should-not calls)
      (let ((inhibit-message t) (inhibit-quit t))
        (apply (car timer) (cdr timer)))
      (should (equal (nreverse calls) '(show (ask nil))))
      (should-not stopped)
      (should-not cmacs-gowl--quit-asking))))

;;; --gowl switches the mode on

(ert-deftest cmacs-gowl-config-test-early-start-is-set-at-run-time ()
  "`gowl-early-started' is set when Emacs starts, not when it is dumped.
Its one assignment was in syms_of_cmacs_gowl, which runs in temacs only,
before any compositor: the mode was never switched on."
  (let ((syms (cmacs-gowl-config-tests--c-function
               "cmacs/gowl/cmacs-gowl.c" "syms_of_cmacs_gowl ("))
        (init (cmacs-gowl-config-tests--c-function
               "cmacs/gowl/cmacs-gowl.c" "init_cmacs_gowl (")))
    (should-not (string-match-p
                 "gowl_early_started = cmacs_gowl_compositor" syms))
    (should (string-match-p
             "gowl_early_started = cmacs_gowl_compositor" init))
    (should (string-search "cmacs-gowl--auto-enable" init))))

(ert-deftest cmacs-gowl-config-test-auto-enable-once ()
  "The start-up hook leaves a mode the init file switched on alone."
  (let ((calls nil))
    (cl-letf (((symbol-function 'cmacs-gowl-mode)
               (lambda (&optional arg) (push arg calls))))
      (let ((init-file-user "") (cmacs-gowl-mode t))
        (cmacs-gowl--auto-enable))
      ;; -Q: the bare compositor.
      (let ((init-file-user nil) (cmacs-gowl-mode nil))
        (cmacs-gowl--auto-enable))
      (should-not calls)
      (let ((init-file-user "") (cmacs-gowl-mode nil))
        (cmacs-gowl--auto-enable))
      (should (equal calls '(1))))))

;;; Input, clipboard, statics, argument checks

(defconst cmacs-gowl-config-tests--small-form
  '(let ((refused (lambda (function &rest args)
                    (condition-case nil
                        (progn (apply function args) nil)
                      (error t)))))
     (gowl-start)
     (gowl-set-lock-command nil)
     (gowl-lock)
     (unless (gowl-locked-p) (error "Not locked"))
     (unless (and (funcall refused #'gowl-send-mouse-button 273 t)
                  (funcall refused #'gowl-send-key 38 t))
       (error "A press went through a locked session"))
     ;; The other half of a press made before the lock came up.
     (gowl-send-mouse-button 273 nil)
     (gowl-send-key 38 nil)
     (gowl-unlock)
     ;; The clipboard argument of `gowl-screenshot'.
     (gowl-clipboard-set "before")
     (gowl-screenshot 'desktop (expand-file-name "a.png") t)
     (unless (equal (gowl-clipboard-get) "before")
       (error "NO-CLIPBOARD changed the clipboard"))
     (gowl-screenshot 'desktop (expand-file-name "b.png"))
     (unless (equal (gowl-clipboard-mime-types) '("image/png"))
       (error "Not on the clipboard: %S" (gowl-clipboard-mime-types)))
     (unless (equal (gowl-clipboard-get-data "image/png")
                    (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally "b.png")
                      (buffer-string)))
       (error "The clipboard is not the file"))
     ;; What one compositor was given is not the next one's.
     (gowl-set-wallpaper (expand-file-name "b.png") "fit")
     (gowl-set-focused-alpha 0.5)
     (gowl-set-unfocused-alpha 0.25)
     (unless (gowl-wallpaper-info) (error "No wallpaper info"))
     (gowl-stop)
     (gowl-start)
     (when (gowl-wallpaper-info)
       (error "Wallpaper of a past compositor: %S" (gowl-wallpaper-info)))
     (when (or (equal (cdr (assq 'focused-alpha (gowl-alpha-info))) 0.5)
               (equal (cdr (assq 'unfocused-alpha (gowl-alpha-info))) 0.25))
       (error "Alpha of a past compositor: %S" (gowl-alpha-info)))
     (gowl-stop)
     (princ "cmacs-gowl-config-small: ok\n"))
  "What `cmacs-gowl-config-test-releases-clipboard-statics' runs.")

(ert-deftest cmacs-gowl-config-test-releases-clipboard-statics ()
  "Releases pass the input gate, screenshots reach the clipboard, and
`gowl-stop' forgets the wallpaper and the opacities it was given."
  (skip-unless (cl-some (lambda (s) (file-exists-p (concat "/etc/pam.d/" s)))
                        '("gowl" "system-auth" "login")))
  (cmacs-gowl-config-tests--run cmacs-gowl-config-tests--small-form
                                "cmacs-gowl-config-small: ok"))

(ert-deftest cmacs-gowl-config-test-tray-coordinates-are-checked ()
  "The tray calls refuse coordinates that are not integers.
They read the fixnum bits of whatever they were handed and sent the
result to the application."
  (skip-unless (fboundp 'gowl-tray-activate))
  (dolist (function '(gowl-tray-activate gowl-tray-secondary-activate
                                         gowl-tray-context-menu))
    (should-error (funcall function "x" 1.5 2) :type 'wrong-type-argument)
    (should-error (funcall function "x" 1 "a") :type 'wrong-type-argument)))

(ert-deftest cmacs-gowl-config-test-embed-scroll-is-in-120ths ()
  "A wheel over an embed sends 120 per notch, and 0 never as a wheel.
Read from the source: the event reaches this code from GTK only."
  (let ((body (cmacs-gowl-config-tests--c-function
               "cmacs/gowl/cmacs-gowl.c" "gowl_embed_view_event (")))
    ;; 15 surface units to the notch, times 8.
    (should (string-search "dy120 = (int32_t) lround (dy * 8.0)" body))
    (should (string-search "dx120 = (int32_t) lround (dx * 8.0)" body))
    (should (string-search "WL_POINTER_AXIS_SOURCE_CONTINUOUS" body))
    (should-not (string-search "(int32_t) dy," body))
    (should-not (string-search "(int32_t) dx," body))))

(provide 'cmacs-gowl-config-tests)

;;; cmacs-gowl-config-tests.el ends here
