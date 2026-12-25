;;; cmacs-lrg-input-tests.el --- Input methods, clipboard and keys of --lrg -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Two tiers, as in cmacs-lrgterm-tests.el: most need only the binary; the
;; ones named `-live-' need an `emacs --lrg' frame and skip without one.  Run
;; those on a private display:
;;
;;   xvfb-run -- src/emacs -Q --lrg -l ert \
;;       -l test/cmacs/cmacs-lrg-input-tests.el \
;;       --eval '(cmacs-lrg-input-tests-run-live "/tmp/result")'
;;
;; What an input method does is injected where LrgInputMethod's signals
;; arrive; the way from the compositor to those signals is tested upstream
;; (deps/libregnum/tests/test-ui-wayland-input.c).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs-lrg-input nil t)

(defconst cmacs-lrg-input-tests--root
  (expand-file-name "../.." (file-name-directory
                             (or load-file-name buffer-file-name))))

(defun cmacs-lrg-input-tests--built-p ()
  (fboundp 'cmacs-lrgterm--chord-char))

(defun cmacs-lrg-input-tests--live-p ()
  (eq (framep (selected-frame)) 'lrg))

;;;; Characters of chords

(ert-deftest cmacs-lrg-input-chord-uses-the-layout ()
  "C-/M- keys type what the layout has on the key, not the US character."
  (skip-unless (cmacs-lrg-input-tests--built-p))
  ;; AZERTY: the key in the place of US A types q.
  (should (equal (cmacs-lrgterm--chord-char ?A nil "q" '(?q)) '(?q)))
  (should (equal (cmacs-lrgterm--chord-char ?A nil "q" nil) '(?q)))
  ;; Cyrillic.
  (should (equal (cmacs-lrgterm--chord-char ?S nil "ы" nil) '(?ы)))
  ;; Shift gives another character than a capital: M-<, here and on QWERTZ.
  (should (equal (cmacs-lrgterm--chord-char ?, t "," '(?<)) '(?<)))
  (should (equal (cmacs-lrgterm--chord-char ?, t "," '(?\;)) '(?\;)))
  ;; None came, as on X11: the US shift of a key the US has there too.
  (should (equal (cmacs-lrgterm--chord-char ?, t "," nil) '(?<)))
  (should (equal (cmacs-lrgterm--chord-char ?A t "a" nil) '(?a)))
  ;; No name for the key at all.
  (should (equal (cmacs-lrgterm--chord-char ?X nil nil nil) '(?x)))
  (should (equal (cmacs-lrgterm--chord-char ?X nil "Space" nil) '(?x))))

(ert-deftest cmacs-lrg-input-chord-pairs-with-its-key ()
  "A repeat of another chord is not taken for this key's character."
  (skip-unless (cmacs-lrg-input-tests--built-p))
  (should (equal (cmacs-lrgterm--chord-char ?P nil "p" '(?n ?n ?p ?x))
                 '(?p ?x)))
  (should (equal (cmacs-lrgterm--chord-char ?P t "p" '(?P)) '(?P))))

;;;; Scale

(ert-deftest cmacs-lrg-input-window-scale ()
  "Frame pixels per window unit, on scaled outputs and without a size."
  (skip-unless (cmacs-lrg-input-tests--built-p))
  (should (= (cmacs-lrgterm--window-scale 1600 800) 2.0))
  (should (= (cmacs-lrgterm--window-scale 1000 800) 1.25))
  (should (= (cmacs-lrgterm--window-scale 800 800) 1.0))
  (should (= (cmacs-lrgterm--window-scale 0 0) 1.0)))

;;;; When an input method is wanted

(defmacro cmacs-lrg-input-tests--in-buffer (&rest body)
  (declare (indent 0))
  `(with-temp-buffer
     (let ((cmacs-lrg-input-method t)
           (inhibit-interaction nil)
           (overriding-terminal-local-map nil))
       ,@body)))

(ert-deftest cmacs-lrg-input-wanted-where-keys-are-text ()
  (skip-unless (featurep 'cmacs-lrg-input))
  (cmacs-lrg-input-tests--in-buffer
    (should (cmacs-lrg-input-method-wanted-p))
    (let ((cmacs-lrg-input-method nil))
      (should-not (cmacs-lrg-input-method-wanted-p)))
    (let ((inhibit-interaction t))
      (should-not (cmacs-lrg-input-method-wanted-p)))
    (let ((current-input-method "TeX"))
      (should-not (cmacs-lrg-input-method-wanted-p)))
    (let ((overriding-terminal-local-map (make-sparse-keymap)))
      (should-not (cmacs-lrg-input-method-wanted-p))
      (let ((isearch-mode t))
        (should (cmacs-lrg-input-method-wanted-p))))
    (setq buffer-read-only t)
    (should-not (cmacs-lrg-input-method-wanted-p))
    (setq major-mode 'vterm-mode)
    (should (cmacs-lrg-input-method-wanted-p))))

(ert-deftest cmacs-lrg-input-never-in-an-evil-command-state ()
  "An input method never gets the keys of Evil's command states."
  (skip-unless (featurep 'cmacs-lrg-input))
  (cmacs-lrg-input-tests--in-buffer
    (defvar evil-local-mode) (defvar evil-state)
    (let ((evil-local-mode t))
      (dolist (state '(normal visual motion operator))
        (let ((evil-state state))
          (should-not (cmacs-lrg-input-method-wanted-p))))
      (dolist (state '(insert replace emacs))
        (let ((evil-state state))
          (should (cmacs-lrg-input-method-wanted-p)))))))

(ert-deftest cmacs-lrg-input-user-hook-can-refuse ()
  (skip-unless (featurep 'cmacs-lrg-input))
  (cmacs-lrg-input-tests--in-buffer
    (let ((cmacs-lrg-input-method-functions (list #'ignore)))
      (should-not (cmacs-lrg-input-method-wanted-p)))))

(ert-deftest cmacs-lrg-input-never-for-a-password ()
  "The password prompt of `read-passwd' is not offered to an input method."
  (skip-unless (featurep 'cmacs-lrg-input))
  (defvar read-passwd-mode)
  (cmacs-lrg-input-tests--in-buffer
    (cl-letf (((symbol-function 'minibufferp) (lambda (&rest _) t)))
      (should (cmacs-lrg-input-method-wanted-p))
      (let ((read-passwd-mode t))
        (should-not (cmacs-lrg-input-method-wanted-p))))))

;;;; Events of the input method

(ert-deftest cmacs-lrg-input-delete-surrounding ()
  "Byte counts delete whole characters and stop at the ends."
  (skip-unless (featurep 'cmacs-lrg-input))
  (with-temp-buffer
    (insert "a日本語b")
    (goto-char 4)                       ; after 本
    ;; Three bytes are 本; one byte is a part of 語.
    (cmacs-lrg-preedit-text '(preedit-text (delete 3 1)))
    (should (equal (buffer-string) "a日b"))
    (should (= (point) 3))
    (cmacs-lrg-preedit-text '(preedit-text (delete 4000000000 4000000000)))
    (should (equal (buffer-string) ""))
    (insert "x")
    (setq buffer-read-only t)
    (cmacs-lrg-preedit-text '(preedit-text (delete 1 0)))
    (should (equal (buffer-string) "x"))))

(ert-deftest cmacs-lrg-input-long-commit-is-typed ()
  "Text too long for the keyboard buffer is typed, control characters not."
  (skip-unless (featurep 'cmacs-lrg-input))
  (let ((unread-command-events (list ?z)))
    (cmacs-lrg-preedit-text (list 'preedit-text (list 'commit "日\C-x\rk")))
    (should (equal unread-command-events '(?日 ?k ?z)))))

;;;; The clipboard

(ert-deftest cmacs-lrg-input-clipboard-asks-our-gtk-frame-directly ()
  "A GTK frame of this Emacs that owns the clipboard is not asked by pipe.
It could answer only once Emacs had stopped waiting for it."
  (skip-unless (featurep 'cmacs-lrg-input))
  (cl-letf (((symbol-function 'framep) (lambda (_) 'pgtk))
            ((symbol-function 'pgtk-selection-owner-p) (lambda (&rest _) t))
            ((symbol-function 'pgtk-get-selection-internal)
             (lambda (&rest args) (list 'direct (nth 1 args))))
            ((symbol-function 'lrg-get-clipboard)
             (lambda (&rest _) (error "Would wait for ourselves"))))
    (should (equal (cmacs-lrg-input-get-selection 'UTF8_STRING)
                   '(direct UTF8_STRING)))
    ;; But not once the lrg window copied something after it.
    (cl-letf (((symbol-function 'lrg-clipboard-owned-p) (lambda () t))
              ((symbol-function 'lrg-get-clipboard) (lambda (&rest _) "ours")))
      (should (equal (cmacs-lrg-input-get-selection 'UTF8_STRING) "ours")))))

(ert-deftest cmacs-lrg-input-clipboard-targets-and-pictures ()
  (skip-unless (featurep 'cmacs-lrg-input))
  (cl-letf (((symbol-function 'cmacs-lrg-input--pgtk-owner) #'ignore)
            ((symbol-function 'lrg-clipboard-types)
             (lambda () '("image/png" "text/plain;charset=utf-8")))
            ((symbol-function 'lrg-get-clipboard-data)
             (lambda (type &rest limits)
               (should (equal limits (list cmacs-lrg-clipboard-timeout
                                           cmacs-lrg-clipboard-max-bytes)))
               (concat type "!"))))
    (let ((targets (append (cmacs-lrg-input-get-selection 'TARGETS) nil)))
      (should (memq 'image/png targets))
      (should (memq 'UTF8_STRING targets)))
    (should (equal (cmacs-lrg-input-get-selection 'image/png) "image/png!"))
    ;; X asks for these too: no reason to read anything.
    (should-not (cmacs-lrg-input-get-selection 'TIMESTAMP))))

(ert-deftest cmacs-lrg-input-glfw-never-reads-the-clipboard-on-wayland ()
  "The blocking read of GLFW is reached only past the Wayland branch."
  (let ((file (expand-file-name "cmacs/lrgterm/cmacs-lrgwindow.c"
                                cmacs-lrg-input-tests--root))
        (calls 0))
    (skip-unless (file-readable-p file))
    (dolist (f (directory-files (file-name-directory file) t
                                "\\`cmacs-.*\\.c\\'"))
      (with-temp-buffer
        (insert-file-contents f)
        (while (re-search-forward "grl_window_get_clipboard_text\\|\
GetClipboardText\\|glfwGetClipboardString" nil t)
          (cl-incf calls)
          (let ((call (point)))
            (save-excursion
              (should (re-search-backward "^DEFUN (\"lrg-get-clipboard\"" nil t))
              (should (re-search-forward "if (lrg_on_wayland ()" call t)))))))
    (should (= calls 1))))

;;;; Libregnum's modes

(ert-deftest cmacs-lrg-input-3d-lists-match-libregnum ()
  "Every arrangement and environment libregnum registers is offered."
  (let ((file (expand-file-name "deps/libregnum/src/term/lrg-mode-registry.c"
                                cmacs-lrg-input-tests--root))
        found)
    (skip-unless (and (file-readable-p file) (require 'cmacs-lrg-3d nil t)))
    (with-temp-buffer
      (insert-file-contents file)
      (while (re-search-forward
              "register_\\(arrangement\\|environment\\) (def, \"\\([^\"]+\\)\""
              nil t)
        (push (match-string 2) found)
        (should (member (match-string 2)
                        (if (equal (match-string 1) "arrangement")
                            cmacs-lrg-3d-arrangements
                          cmacs-lrg-3d-environments)))))
    (should (>= (length found) 11))
    (when (require 'cmacs-lrgterm-tools nil t)
      (should (equal cmacs-lrgterm-tools--arrangements
                     cmacs-lrg-3d-arrangements))
      (should (equal cmacs-lrgterm-tools--environments
                     cmacs-lrg-3d-environments)))))

;;;; On an lrg frame

(defun cmacs-lrg-input-tests--type (seconds &rest keys)
  "Run a command loop for SECONDS, with KEYS injected at its start.
Each of KEYS is the argument list of a function whose name is its car."
  (let ((timers (list (run-at-time 0.15 nil
                                   (lambda ()
                                     (dolist (k keys) (apply (car k) (cdr k)))))
                      (run-at-time seconds nil
                                   (lambda () (throw 'exit nil))))))
    (unwind-protect (recursive-edit)
      (mapc #'cancel-timer timers))))

(defmacro cmacs-lrg-input-tests--in-frame (&rest body)
  "Run BODY in a fresh writable buffer of the selected window."
  (declare (indent 0))
  `(let ((buf (generate-new-buffer "*lrg-input*")))
     (unwind-protect
         (progn (switch-to-buffer buf) (fundamental-mode) ,@body)
       (kill-buffer buf))))

(ert-deftest cmacs-lrg-input-live-dead-key-types-nothing ()
  "A dead key inserts nothing itself, and the next key the composed character."
  (skip-unless (cmacs-lrg-input-tests--live-p))
  (cmacs-lrg-input-tests--in-frame
    (cmacs-lrg-input-tests--type
     0.8 '(cmacs-lrgterm--inject-key ?\' nil)
     '(cmacs-lrgterm--inject-key ?E ?é)
     '(cmacs-lrgterm--inject-key ?X ?x))
    (should (equal (buffer-string) "éx"))))

(ert-deftest cmacs-lrg-input-live-chord-of-another-layout ()
  "The chord the keyboard says is the one that runs."
  (skip-unless (cmacs-lrg-input-tests--live-p))
  (cmacs-lrg-input-tests--in-frame
    (let (ran)
      (local-set-key (kbd "C-q") (lambda () (interactive) (push 'q ran)))
      (local-set-key (kbd "C-a") (lambda () (interactive) (push 'a ran)))
      (local-set-key (kbd "M-<") (lambda () (interactive) (push '< ran)))
      (cmacs-lrg-input-tests--type
       0.6 (list 'cmacs-lrgterm--inject-key ?A ?q (ash 1 26))
       (list 'cmacs-lrgterm--inject-key ?, ?< (logior (ash 1 27) (ash 1 25))))
      (should (equal (nreverse ran) '(q <))))))

(ert-deftest cmacs-lrg-input-live-compose-and-commit ()
  "A preedit shows and is not in the text; a commit is typed."
  (skip-unless (cmacs-lrg-input-tests--live-p))
  (cmacs-lrg-input-tests--in-frame
    (let (shown)
      (cmacs-lrg-input-tests--type
       0.8 '(cmacs-lrgterm--inject-input-method preedit "にほん")
       (list 'run-at-time 0.2 nil
             (lambda ()
               (setq shown (list (buffer-string)
                                 (overlay-get pgtk-preedit-overlay
                                              'before-string)))
               (cmacs-lrgterm--inject-input-method 'preedit nil)
               (cmacs-lrgterm--inject-input-method 'commit "日本x")
               (cmacs-lrgterm--inject-input-method 'delete 1 0)
               (cmacs-lrgterm--inject-input-method 'commit "語"))))
      (should (equal (car shown) ""))
      (should (equal (substring-no-properties (cadr shown)) "にほん"))
      (should (equal (buffer-string) "日本語"))
      (should (equal (overlay-get pgtk-preedit-overlay 'before-string) "")))))

(ert-deftest cmacs-lrg-input-live-commands-get-no-input-method ()
  "What an input method sends where keys are commands is dropped."
  (skip-unless (cmacs-lrg-input-tests--live-p))
  (cmacs-lrg-input-tests--in-frame
    (let (state)
      (setq buffer-read-only t)
      (cmacs-lrg-input-method-update)
      (cmacs-lrg-input-tests--type
       0.5 '(cmacs-lrgterm--inject-input-method commit "k")
       (list 'run-at-time 0.1 nil
             (lambda () (setq state (cmacs-lrgterm-input-method-state)))))
      (should-not (plist-get state :enabled))
      (should (equal (buffer-string) "")))))

(ert-deftest cmacs-lrg-input-live-caret-follows-point ()
  (skip-unless (cmacs-lrg-input-tests--live-p))
  (cmacs-lrg-input-tests--in-frame
    (let ((caret (lambda (text)
                   (let (got)
                     (insert text)
                     (cmacs-lrg-input-tests--type
                      0.5 (list 'run-at-time 0.2 nil
                                (lambda ()
                                  (setq got (plist-get
                                             (cmacs-lrgterm-input-method-state)
                                             :caret)))))
                     got))))
      (let ((a (funcall caret "x")) (b (funcall caret "xxxx\nxxxxxxxx")))
        (should (> (nth 3 a) 4))
        (should (> (nth 0 b) (nth 0 a)))
        (should (> (nth 1 b) (nth 1 a)))))))

(ert-deftest cmacs-lrg-input-live-own-clipboard-at-once ()
  "What we put on the clipboard comes from our own copy."
  (skip-unless (cmacs-lrg-input-tests--live-p))
  (gui-set-selection 'CLIPBOARD "own é copy")
  (let ((start (float-time)))
    (should (equal (gui-get-selection 'CLIPBOARD 'UTF8_STRING) "own é copy"))
    (should (< (- (float-time) start) 0.2)))
  (should (memq 'UTF8_STRING
                (append (gui-get-selection 'CLIPBOARD 'TARGETS) nil))))

(ert-deftest cmacs-lrg-input-live-pointer-shapes ()
  "The pointer is a beam over text and a hand over a link."
  (skip-unless (cmacs-lrg-input-tests--live-p))
  ;; In 3D a frame pixel is somewhere else in the window.
  (skip-unless (equal (cmacs-lrg-render-mode) "2d"))
  (cmacs-lrg-input-tests--in-frame
    (insert "plain text here\n" (propertize "a link here" 'mouse-face 'highlight
                                           'pointer 'hand)
            "\n")
    (redisplay t)
    (let ((at (lambda (pos)
                (let ((xy (posn-x-y (posn-at-point pos)))
                      (e (window-inside-pixel-edges)))
                  (cmacs-lrgterm--inject-mouse (+ 3 (car e) (car xy))
                                               (+ 5 (cadr e) (cdr xy)))
                  (sit-for 0.2)
                  (cmacs-lrgterm--pointer-shape)))))
      (should (= (funcall at 3) 2))
      (should (= (funcall at 20) 4)))))

(defun cmacs-lrg-input-tests-run-live (file)
  "Run the live tests, write the outcome to FILE and leave Emacs."
  (run-at-time
   1 nil
   (lambda ()
     (let* ((lines nil)
            (stats (ert-run-tests
                    "cmacs-lrg-input-live"
                    (lambda (event &rest args)
                      (when (eq event 'test-ended)
                        (let ((test (nth 1 args)) (result (nth 2 args)))
                          (push (format "%s %S %s"
                                        (cond ((ert-test-passed-p result) "ok")
                                              ((ert-test-skipped-p result)
                                               "skip")
                                              (t "FAIL"))
                                        (ert-test-name test)
                                        (if (ert-test-result-with-condition-p
                                             result)
                                            (ert-test-result-with-condition-condition
                                             result)
                                          ""))
                                lines)))))))
       (write-region (concat (string-join (nreverse lines) "\n")
                             (format "\n%d run, %d unexpected\n"
                                     (ert-stats-completed stats)
                                     (ert-stats-completed-unexpected stats)))
                     nil file))
     (let ((kill-emacs-query-functions nil)) (kill-emacs 0)))))

(provide 'cmacs-lrg-input-tests)

;;; cmacs-lrg-input-tests.el ends here
