;;; cmacs-gowl-elisp-fixes-tests.el --- Regression tests for the gowl Elisp layer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Regressions from the 2026-12-11 gowl bug hunt, in the Elisp half of
;; `cmacs --gowl' (lisp/cmacs/cmacs-gowl*.el).  Each test names the
;; finding it guards.  The C DEFUNs are replaced with `cl-letf' stubs
;; that take &rest, because a DEFUN's arity is not what `cl-letf' sees
;; once the test is byte-compiled; nothing here needs a compositor.
;;
;; The staged-window and desktop findings (#53, #54, #55, #62) are in
;; cmacs-gowl-stage-tests.el and cmacs-brigade-desktop-hop-tests.el,
;; beside the fake compositors they need.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-gowl)
(require 'cmacs-gowl-spatial)
(require 'cmacs-gowl-gabbrev)
(require 'cmacs-gowl-emoji)
(require 'cmacs-gowl-stickers)
(require 'cmacs-gowl-macro)

;;;; #43: one failing module-event handler costs the others nothing

(ert-deftest cmacs-gowl-elisp-test-bridge-isolates-handlers ()
  "A signalling handler does not stop the later ones (bug-hunt #43).
`run-hook-with-args' stopped at the first error, so a gabbrev render
into a read-only buffer cost every later module-event handler."
  (let* ((ran nil)
         (cmacs-gowl-module-event-functions
          (list (lambda (_m _t) (error "Boom"))
                (lambda (m text) (push (list m text) ran))))
         (bridge (cmacs-gowl--bridge 'cmacs-gowl-module-event-functions))
         (inhibit-message t))
    (funcall bridge "gabbrev" "rendered x")
    (should (equal ran '(("gabbrev" "rendered x"))))))

(ert-deftest cmacs-gowl-elisp-test-bridge-passes-the-monitor ()
  "A monitor bridge still puts the monitor first."
  (let* ((got nil)
         (cmacs-gowl-tag-changed-functions
          (list (lambda (&rest args) (setq got args))))
         (bridge (cmacs-gowl--bridge 'cmacs-gowl-tag-changed-functions
                                     'mon)))
    (funcall bridge)
    (should (equal got '(mon)))))

;;;; #47: an unplugged monitor's connections are dropped

(ert-deftest cmacs-gowl-elisp-test-unbridge-monitor ()
  "Monitor-removed disconnects that monitor's bridges (bug-hunt #47)."
  (let ((cmacs-gowl--monitor-bridges nil)
        (live '(mon-a mon-b))
        (disconnected nil)
        (handle 0))
    (cl-letf (((symbol-function 'gowl-monitor-info)
               (lambda (m &rest _) (list (cons 'name (symbol-name m)))))
              ((symbol-function 'gowl-list-monitors)
               (lambda (&rest _) live))
              ((symbol-function 'gobject-connect)
               (lambda (&rest _) (cl-incf handle)))
              ((symbol-function 'gobject-disconnect)
               (lambda (obj h &rest _) (push (cons obj h) disconnected))))
      (cmacs-gowl--bridge-monitor 'mon-a)
      (cmacs-gowl--bridge-monitor 'mon-b)
      (should (= (length cmacs-gowl--monitor-bridges) 4))
      ;; mon-b is unplugged.
      (setq live '(mon-a))
      (cmacs-gowl--unbridge-monitor 'mon-b)
      (should (= (length disconnected) 2))
      (should (cl-every (lambda (d) (eq (car d) 'mon-b)) disconnected))
      (should (= (length cmacs-gowl--monitor-bridges) 2))
      (should (cl-every (lambda (b) (equal (car b) "mon-a"))
                        cmacs-gowl--monitor-bridges)))))

;;;; #44: spatial mode reads the real key

(ert-deftest cmacs-gowl-elisp-test-spatial-mode-follows-tags ()
  "The handler reads `tags' and finds the lowest set bit (bug-hunt #44).
It read `active-tags', which no monitor carries, and called `logbitp',
which Emacs does not have."
  (let ((cmacs-gowl-spatial-map '((2 . "/tmp/cmacs-spatial-test.org")))
        (cmacs-gowl-spatial--current-tag nil)
        (cmacs-gowl-spatial--configs (make-hash-table :test 'eql))
        (opened nil))
    (cl-letf (((symbol-function 'gowl-focused-monitor) (lambda (&rest _) 'mon))
              ((symbol-function 'gowl-monitor-info)
               (lambda (&rest _) '((name . "DP-1") (tags . 6))))
              ((symbol-function 'find-file)
               (lambda (f &rest _) (setq opened f))))
      (cmacs-gowl-spatial--on-tag-changed-1 'mon)
      (should (eql cmacs-gowl-spatial--current-tag 2))
      (should (equal opened "/tmp/cmacs-spatial-test.org")))))

;;;; #45: turning clipboard sync off puts the old functions back

(ert-deftest cmacs-gowl-elisp-test-clipboard-sync-restores ()
  "Disabling the mode restores the previous interprogram functions.
It set them to nil, leaving kill and yank with no clipboard at all
\(bug-hunt #45)."
  (let ((interprogram-cut-function #'ignore)
        (interprogram-paste-function #'always)
        (cmacs-gowl--saved-interprogram-cut nil)
        (cmacs-gowl--saved-interprogram-paste nil)
        (cmacs-gowl-clipboard-sync-mode nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) nil))
              ((symbol-function 'gowl-clipboard-watch)
               (lambda (&rest _) nil))
              ((symbol-function 'gowl-clipboard-unwatch)
               (lambda (&rest _) nil)))
      (cmacs-gowl-clipboard-sync-mode 1)
      (should (eq interprogram-cut-function #'cmacs-gowl--interprogram-cut))
      ;; A second enable does not save our own functions as "previous".
      (cmacs-gowl-clipboard-sync-mode 1)
      (cmacs-gowl-clipboard-sync-mode -1)
      (should (eq interprogram-cut-function #'ignore))
      (should (eq interprogram-paste-function #'always)))))

;;;; hunt 3 clipboard: primary is opt-in, the watch outlives gowl

(ert-deftest cmacs-gowl-elisp-test-clipboard-sync-primary-opt-in ()
  "The mode asks for the clipboard alone unless primary is wanted.
The watch pushed every PRIMARY selection -- every region Emacs itself
activated, one per command -- into the kill ring.  It is also asked
for when gowl is not running yet: the C side remembers it and
`gowl-start' connects it."
  (let ((interprogram-cut-function #'ignore)
        (interprogram-paste-function #'always)
        (cmacs-gowl--saved-interprogram-cut nil)
        (cmacs-gowl--saved-interprogram-paste nil)
        (cmacs-gowl-clipboard-sync-mode nil)
        (asked nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) nil))
              ((symbol-function 'gowl-clipboard-watch)
               (lambda (&rest args) (push args asked) nil))
              ((symbol-function 'gowl-clipboard-unwatch)
               (lambda (&rest _) nil)))
      (let ((cmacs-gowl-clipboard-sync-primary nil))
        (cmacs-gowl-clipboard-sync-mode 1)
        (should (equal asked '((nil))))
        (cmacs-gowl-clipboard-sync-mode -1))
      (setq asked nil)
      (let ((cmacs-gowl-clipboard-sync-primary t))
        (cmacs-gowl-clipboard-sync-mode 1)
        (should (equal asked '((t))))
        (cmacs-gowl-clipboard-sync-mode -1)))))

;;;; review F4: a kill does not re-ask for the watch

(ert-deftest cmacs-gowl-elisp-test-kill-leaves-the-watch-alone ()
  "A kill does not call `gowl-clipboard-watch'.
Every kill re-armed the watch with `cmacs-gowl-clipboard-sync-primary',
so a change of the option took effect at the next kill (its docstring
says at the next enable), and a `gowl-clipboard-watch' or
`gowl-clipboard-unwatch' called by hand was undone by the next kill.
The C side keeps the watch across `gowl-stop' and `gowl-start' itself."
  (let ((asked nil)
        (cmacs-gowl-clipboard-sync-mode t)
        (cmacs-gowl-clipboard-sync-primary t))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-clipboard-watch)
               (lambda (&rest args) (push args asked) nil))
              ((symbol-function 'gowl-clipboard-set) (lambda (&rest _) t))
              ((symbol-function 'gowl-clipboard-set-transient)
               (lambda (&rest _) t)))
      (let ((this-command 'kill-region) (real-this-command 'kill-region))
        (cmacs-gowl--interprogram-cut "text"))
      (should-not asked))))

;;;; hunt 3 clipboard #4: a secret killed in Emacs goes transient

(ert-deftest cmacs-gowl-elisp-test-interprogram-cut-transient ()
  "A secret's kill reaches the Wayland clipboard marked transient.
Every kill was an ordinary copy, so a password copied with
`password-store-copy' was written to gowl's clipboard history on disk."
  (let ((sent nil)
        (cmacs-gowl-clipboard-sync-mode nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-clipboard-set)
               (lambda (text &rest _) (push (list 'plain text) sent)))
              ((symbol-function 'gowl-clipboard-set-transient)
               (lambda (text &rest _) (push (list 'transient text) sent))))
      (let ((this-command 'kill-region) (real-this-command 'kill-region))
        (cmacs-gowl--interprogram-cut "ordinary")
        ;; Bound by the caller.
        (let ((cmacs-gowl-clipboard-transient t))
          (cmacs-gowl--interprogram-cut "bound"))
        ;; Marked on the text.
        (cmacs-gowl--interprogram-cut
         (propertize "marked" 'cmacs-gowl-transient t)))
      ;; Copied by a command on the list.
      (let ((this-command 'password-store-copy)
            (real-this-command 'password-store-copy))
        (cmacs-gowl--interprogram-cut "hunter2"))
      (should (equal (nreverse sent)
                     '((plain "ordinary") (transient "bound")
                       (transient "marked") (transient "hunter2")))))))

;;;; #56: a transient (password-manager) clip never reaches the kill ring

(ert-deftest cmacs-gowl-elisp-test-paste-skips-transient ()
  "The yank path skips what the watch path skips (bug-hunt #56)."
  (let ((kill-ring nil)
        (transient t))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-clipboard-get)
               (lambda (&rest _) "hunter2"))
              ((symbol-function 'gowl-clipboard-transient-p)
               (lambda (&rest _) transient)))
      (should-not (cmacs-gowl--interprogram-paste))
      (setq transient nil)
      (should (equal (cmacs-gowl--interprogram-paste) "hunter2")))))

;;;; #60: the kill ring is not broadcast as IPC event lines

(ert-deftest cmacs-gowl-elisp-test-kill-ring-sync-sends-no-text ()
  "Kill text goes to the clipboard; subscribers get a notice only.
Raw text in `EVENT clipboard %s' forged extra event lines with its
newlines and broadcast the kill ring (bug-hunt #60)."
  (let ((kill-ring (list "secret\nEVENT lock-changed 0"))
        (events nil) (set nil))
    (cl-letf (((symbol-function 'gowl-ipc-push-event)
               (lambda (line &rest _) (push line events)))
              ((symbol-function 'gowl-clipboard-set)
               (lambda (text &rest _) (setq set text))))
      (cmacs-gowl-kill-ring-sync)
      (should (equal set "secret\nEVENT lock-changed 0"))
      (should (equal events '("EVENT clipboard emacs 27")))
      (should-not (string-match-p "secret\\|\n" (car events))))))

;;;; #46: a Lisp gabbrev render leaves point after the expansion

(ert-deftest cmacs-gowl-elisp-test-gabbrev-render-point-after ()
  "With the default (advancing) marker point ends after the text (#46)."
  (with-temp-buffer
    (insert "hello ")
    (let ((m (copy-marker (point) t)))
      (puthash "emacs-t1" m cmacs-gowl-gabbrev--renders)
      (cmacs-gowl-gabbrev--handle-event cmacs-gowl-gabbrev--module
                                        "rendered emacs-t1 \"WORLD\"")
      (should (equal (buffer-string) "hello WORLD"))
      (should (= (point) (point-max)))))
  ;; A non-advancing marker, as `cmacs-gowl-gabbrev-render' callers pass.
  (with-temp-buffer
    (insert "a  b")
    (goto-char 3)
    (let ((m (copy-marker (point))))
      (puthash "emacs-t2" m cmacs-gowl-gabbrev--renders)
      (cmacs-gowl-gabbrev--handle-event cmacs-gowl-gabbrev--module
                                        "rendered emacs-t2 \"X\"")
      (should (equal (buffer-string) "a X b"))
      (should (= (point) 4)))))

(ert-deftest cmacs-gowl-elisp-test-gabbrev-render-read-only ()
  "A render into a read-only buffer is reported, not signalled."
  (with-temp-buffer
    (insert "ro ")
    (let ((m (copy-marker (point) t))
          (inhibit-message t))
      (puthash "emacs-t3" m cmacs-gowl-gabbrev--renders)
      (setq buffer-read-only t)
      (cmacs-gowl-gabbrev--handle-event cmacs-gowl-gabbrev--module
                                        "rendered emacs-t3 \"X\"")
      (should (equal (buffer-string) "ro ")))))

;;;; #48: keybinds are removed before they are added

(defmacro cmacs-gowl-elisp-tests--with-binds (&rest body)
  "Run BODY with gowl's keybind DEFUNs recording into `calls'."
  (declare (indent 0))
  `(let ((calls nil))
     (cl-letf (((symbol-function 'gowl-add-keybind)
                (lambda (key &rest _) (push (list 'add key) calls)))
               ((symbol-function 'gowl-remove-keybind)
                (lambda (key &rest _) (push (list 'remove key) calls) 0)))
       ,@body)))

(ert-deftest cmacs-gowl-elisp-test-emoji-key-rebinds-cleanly ()
  "Binding again replaces; a changed key unbinds the old (bug-hunt #48)."
  (let ((cmacs-gowl-emoji--bound-key nil)
        (cmacs-gowl-emoji-key "Super+Ctrl+period"))
    (cmacs-gowl-elisp-tests--with-binds
      (cmacs-gowl-emoji--bind-key)
      (cmacs-gowl-emoji--bind-key)
      ;; Never two adds without a remove of the same key in between.
      (should (equal (reverse calls)
                     '((remove "Super+Ctrl+period") (add "Super+Ctrl+period")
                       (remove "Super+Ctrl+period") (remove "Super+Ctrl+period")
                       (add "Super+Ctrl+period"))))
      (setq calls nil)
      (setq cmacs-gowl-emoji-key "Super+e")
      (cmacs-gowl-emoji--bind-key)
      (should (equal (reverse calls)
                     '((remove "Super+Ctrl+period") (remove "Super+e")
                       (add "Super+e"))))
      (should (equal cmacs-gowl-emoji--bound-key "Super+e")))))

(ert-deftest cmacs-gowl-elisp-test-stickers-and-gabbrev-keys ()
  "The stickers and gabbrev keys are removed before they are added (#48)."
  (let ((cmacs-gowl-stickers--bound-key nil)
        (cmacs-gowl-stickers-key "Super+semicolon")
        (cmacs-gowl-gabbrev--bound-key nil)
        (cmacs-gowl-gabbrev-search-key "Super+Alt+e"))
    (cmacs-gowl-elisp-tests--with-binds
      (cmacs-gowl-stickers--bind-key)
      (cmacs-gowl-gabbrev--bind-keys)
      (should (equal (reverse calls)
                     '((remove "Super+semicolon") (add "Super+semicolon")
                       (remove "Super+Alt+e") (add "Super+Alt+e")))))))

(ert-deftest cmacs-gowl-elisp-test-macro-bind-replaces ()
  "`cmacs-gowl-macro-bind' removes the key's old bind first (#48)."
  (cmacs-gowl-elisp-tests--with-binds
    (cl-letf (((symbol-function 'cmacs-gowl-macro-ensure)
               (lambda (&rest _) t)))
      (cmacs-gowl-macro-bind "Super+s" "snap")
      (should (equal (reverse calls)
                     '((remove "Super+s") (add "Super+s")))))))

(ert-deftest cmacs-gowl-elisp-test-server-frame-hook-is-named ()
  "The server frame hook is a named function (#48).
A fresh lambda per `gowl-start' grew the hook by one each time, and
could never be removed by name.  Checked in the source: every
`add-hook' on that hook in cmacs-gowl.el adds a #\='symbol."
  (should (fboundp 'cmacs-gowl--tile-server-frame))
  (let ((file (locate-library "cmacs-gowl.el")))
    (skip-unless file)
    (with-temp-buffer
      (insert-file-contents file)
      (emacs-lisp-mode)
      (let ((found 0))
        (while (re-search-forward
                "(add-hook[ \t\n]+'server-after-make-frame-hook" nil t)
          (cl-incf found)
          (let ((fn (read (current-buffer))))
            (should (eq (car-safe fn) 'function))
            (should (symbolp (cadr fn)))))
        (should (> found 0))))))

;;;; #52: gowl-embed never takes a staged window, and gives up

(defmacro cmacs-gowl-elisp-tests--with-embed (staged &rest body)
  "Run BODY with one embedded client mapped; STAGED says whether it is."
  (declare (indent 1))
  `(let ((calls nil)
         (gowl-embed--pending nil)
         (gowl-embed--pending-timer nil))
     (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
               ((symbol-function 'gowl-list-clients)
                (lambda (&rest _) '(the-window)))
               ((symbol-function 'gowl-client-pid) (lambda (&rest _) 999))
               ((symbol-function 'gowl-client-info)
                (lambda (&rest _) '((id . 7) (app-id . "librewolf")
                                    (embedded . t))))
               ((symbol-function 'gowl-client-staged-p)
                (lambda (&rest _) ,staged))
               ((symbol-function 'gowl-set-client-embedded)
                (lambda (c &rest _) (push (list 'embedded c) calls)))
               ((symbol-function 'gowl-set-client-border-width) #'ignore)
               ((symbol-function 'gowl-position-embedded)
                (lambda (c &rest _) (push (list 'positioned c) calls)))
               ((symbol-function 'gowl-set-client-visible) #'ignore)
               ((symbol-function 'gowl-usable-area)
                (lambda (&rest _) '(0 0 100 100)))
               ((symbol-function 'gowl-gaps-info) #'ignore)
               ((symbol-function 'gowl-embed--ensure-health-timer) #'ignore)
               ((symbol-function 'window-inside-absolute-pixel-edges)
                (lambda (&rest _) '(0 0 80 24))))
       (unwind-protect
           (progn ,@body)
         (when (timerp gowl-embed--pending-timer)
           (cancel-timer gowl-embed--pending-timer))
         (dolist (b (buffer-list))
           (when (string-prefix-p "*gowl: " (buffer-name b))
             (let ((kill-buffer-hook nil)) (kill-buffer b))))))))

(ert-deftest cmacs-gowl-elisp-test-embed-skips-staged ()
  "The fallback never embeds a staged window (bug-hunt #52).
Staged windows are `isembedded' to gowl, so the no-pid-match fallback
took an agent's staged window and showed it in the person's Emacs."
  (cmacs-gowl-elisp-tests--with-embed t
    (setq gowl-embed--pending
          (list (list 123 (selected-window) "foot" (+ (float-time) 60))))
    (gowl-embed--check-pending)
    (should-not calls)
    ;; Still waiting for its own window.
    (should (= (length gowl-embed--pending) 1))))

(ert-deftest cmacs-gowl-elisp-test-embed-takes-unstaged ()
  "An ordinary embedded window is still taken by the fallback."
  (cmacs-gowl-elisp-tests--with-embed nil
    (setq gowl-embed--pending
          (list (list 123 (selected-window) "foot" (+ (float-time) 60))))
    (gowl-embed--check-pending)
    (should (assq 'embedded calls))
    (should-not gowl-embed--pending)))

(ert-deftest cmacs-gowl-elisp-test-embed-pending-expires ()
  "A pending embed past its deadline is dropped and the poll stops (#52)."
  (cmacs-gowl-elisp-tests--with-embed t
    (setq gowl-embed--pending
          (list (list 123 (selected-window) "foot" (- (float-time) 1))))
    (setq gowl-embed--pending-timer (run-with-timer 3600 nil #'ignore))
    (let ((inhibit-message t))
      (gowl-embed--check-pending))
    (should-not gowl-embed--pending)
    (should-not gowl-embed--pending-timer)
    (should-not calls)))

(ert-deftest cmacs-gowl-elisp-test-embed-timeout-is-a-defcustom ()
  "The wait is tunable."
  (should (custom-variable-p 'gowl-embed-pending-timeout))
  (should (numberp gowl-embed-pending-timeout)))

;;;; #50, #51: the hotkey tools that read keys or bind them are privileged

(ert-deftest cmacs-gowl-elisp-test-hotkey-privileges ()
  "History (the keys typed) and add (a lasting bind) need naming.
`*' swept them in, so any agent could read the last 64 keys typed or
bind a real key to {send:}/{shell:} (bug-hunt #50, #51)."
  (skip-unless (fboundp 'cmacs-brigade-tool-privileged-p))
  (dolist (tool '("gowl_hotkey_history" "gowl_hotkey_add" "gowl_hotkey_send"))
    (should (cmacs-brigade-tool-privileged-p tool)))
  (dolist (tool '("gowl_hotkey_fire" "gowl_hotkey_list" "gowl_hotkey_status"))
    (should-not (cmacs-brigade-tool-privileged-p tool))))

(provide 'cmacs-gowl-elisp-fixes-tests)

;;; cmacs-gowl-elisp-fixes-tests.el ends here
