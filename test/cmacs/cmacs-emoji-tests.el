;;; cmacs-emoji-tests.el --- ERT tests for emoji under cmacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Four kinds of test:
;;
;;   - The module settings (cmacs-gowl-emoji.el): the alist the module
;;     gets, the live push from each variable's setter, deny/allow, the
;;     `insert-emacs' event, the key, and `enabled' switching the module
;;     off.  The compositor is stubbed (deps/gowl/tests/test-emoji-
;;     module.c covers the module's side).
;;   - The DEFUNs and the picker, in a CHILD Emacs whose XDG_STATE_HOME
;;     and XDG_CONFIG_HOME are temporary: the index reads them with C's
;;     getenv(), which `setenv' does not reach.  The user's stats file
;;     and emoji.yaml are never touched.
;;   - Shared recents: a use counted by one process is the first recent
;;     emoji of another.
;;   - Consistency: both modules are in cmacs's default gowl set, and
;;     the manual shows the examples file's recipes verbatim.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs nil 'noerror)
(eval-and-compile
  (when (fboundp 'cmacs-emoji-search)
    (require 'cmacs-gowl-emoji)
    (require 'cmacs-gowl-stickers)))

(defvar cmacs-gowl-emoji-skin-tone)
(defvar cmacs-gowl-emoji-paste-mode)
(defvar cmacs-gowl-emoji-copy-only-apps)
(defvar cmacs-gowl-emoji-custom-file)
(defvar cmacs-gowl-emoji-save-rules)
(defvar cmacs-gowl-emoji-enabled)
(defvar cmacs-gowl-emoji-key)
(defvar cmacs-gowl-stickers-key)
(defvar cmacs-gowl-emoji--bound-key)
(defvar cmacs-gowl-stickers--bound-key)

(defconst cmacs-emoji-tests--root
  (expand-file-name "../.." (file-name-directory
                             (or load-file-name buffer-file-name)))
  "The cmacs source tree.")

(defconst cmacs-emoji-tests--fire "\N{FIRE}" "🔥.")

;;;; Settings

(defmacro cmacs-emoji-tests--with-settings (&rest body)
  "Run BODY with every setting bound to its default, the index untouched."
  (declare (indent 0))
  `(let ((cmacs-gowl-emoji-skin-tone 'none)
         (cmacs-gowl-emoji-paste-mode 'auto)
         (cmacs-gowl-emoji-copy-only-apps nil)
         (cmacs-gowl-emoji-custom-file nil)
         (cmacs-gowl-emoji-save-rules nil))
     (cl-letf (((symbol-function 'cmacs-gowl-emoji--apply-index) #'ignore))
       ,@body)))

(ert-deftest cmacs-emoji-test-settings-alist ()
  "The module gets dashed keys, a tone name and newline-joined globs."
  (skip-unless (fboundp 'cmacs-gowl-emoji--settings))
  (cmacs-emoji-tests--with-settings
    (let ((cmacs-gowl-emoji-skin-tone 'medium-dark)
          (cmacs-gowl-emoji-copy-only-apps '("signal" "org.libreoffice.*")))
      (let ((s (cmacs-gowl-emoji--settings)))
        (should (equal (cdr (assoc "skin-tone" s)) "medium-dark"))
        (should (equal (cdr (assoc "paste-mode" s)) "auto"))
        (should (equal (cdr (assoc "copy-only-apps" s)) "signal\norg.libreoffice.*"))
        (should (equal (cdr (assoc "emacs-insert" s)) "true"))
        (should (equal (cdr (assoc "custom-file" s)) ""))))))

(ert-deftest cmacs-emoji-test-setter-pushes-live ()
  "Setting a variable while gowl runs reconfigures the module at once."
  (skip-unless (fboundp 'cmacs-gowl-emoji-apply))
  (cmacs-emoji-tests--with-settings
    (let ((pushed nil))
      (cl-letf (((symbol-function 'cmacs-gowl-emoji--running-p) (lambda () t))
                ((symbol-function 'gowl-configure-module)
                 (lambda (&rest args) (push args pushed))))
        (customize-set-variable 'cmacs-gowl-emoji-skin-tone 'light)
        (should pushed)
        (should (equal (car (car pushed)) "emoji"))
        (should (equal (cdr (assoc "skin-tone" (cadr (car pushed)))) "light"))))))

(ert-deftest cmacs-emoji-test-deny-and-allow ()
  "deny-app adds to the copy-only list; allow-app takes it off."
  (skip-unless (fboundp 'cmacs-gowl-emoji-deny-app))
  (cmacs-emoji-tests--with-settings
    (cl-letf (((symbol-function 'cmacs-gowl-emoji--running-p) (lambda () nil)))
      (cmacs-gowl-emoji-deny-app "signal")
      (should (equal cmacs-gowl-emoji-copy-only-apps '("signal")))
      (cmacs-gowl-emoji-deny-app "signal")
      (should (equal cmacs-gowl-emoji-copy-only-apps '("signal")))
      (cmacs-gowl-emoji-allow-app "signal")
      (should-not cmacs-gowl-emoji-copy-only-apps))))

(ert-deftest cmacs-emoji-test-insert-emacs-event ()
  "`insert-emacs TEXT' inserts TEXT at point, from a timer; spaces kept."
  (skip-unless (fboundp 'cmacs-gowl-emoji--on-module-event))
  (let ((got nil))
    (cl-letf (((symbol-function 'cmacs-gowl-emoji--insert-here)
               (lambda (text) (push text got))))
      (cmacs-gowl-emoji--on-module-event "emoji" "insert-emacs (ツ) hi")
      (should-not got)
      (cmacs-gowl-emoji--on-module-event "stickers" "insert-emacs nope")
      (let ((deadline (+ (float-time) 2)))
        (while (and (null got) (< (float-time) deadline))
          (accept-process-output nil 0.05)))
      (should (equal got '("(ツ) hi"))))))

(ert-deftest cmacs-emoji-test-keys ()
  "`:' opens on the emoji search, `;' on the sticker search."
  (skip-unless (fboundp 'cmacs-gowl-emoji--bind-key))
  (let ((binds nil)
        (cmacs-gowl-emoji-key "Super+Ctrl+period")
        (cmacs-gowl-stickers-key "Super+semicolon")
        (cmacs-gowl-emoji--bound-key nil)
        (cmacs-gowl-stickers--bound-key nil))
    (cl-letf (((symbol-function 'gowl-add-keybind)
               (lambda (&rest args) (push args binds)))
              ;; Each bind removes the key's old binds first.
              ((symbol-function 'gowl-remove-keybind)
               (lambda (&rest _) 0)))
      (cmacs-gowl-emoji--bind-key)
      (cmacs-gowl-stickers--bind-key))
    (should (member '("Super+Ctrl+period" ipc-command "menu-filter :" "Search emoji")
                    binds))
    (should (member '("Super+semicolon" ipc-command "menu-filter ;" "Search stickers")
                    binds))))

(ert-deftest cmacs-emoji-test-disabled-switches-off ()
  "With `cmacs-gowl-emoji-enabled' nil, start disables the module."
  (skip-unless (fboundp 'cmacs-gowl-emoji--on-start))
  (let ((calls nil)
        (cmacs-gowl-emoji-enabled nil))
    (cl-letf (((symbol-function 'gowl-disable-module)
               (lambda (m) (push (list 'disable m) calls)))
              ((symbol-function 'cmacs-gowl-emoji-start)
               (lambda () (push 'start calls))))
      (cmacs-gowl-emoji--on-start)
      (should (equal calls '((disable "emoji"))))
      (setq calls nil)
      (let ((cmacs-gowl-emoji-enabled t))
        (cmacs-gowl-emoji--on-start))
      (should (equal calls '(start))))))

;;;; Consistency

(ert-deftest cmacs-emoji-test-default-modules ()
  "Both stickers and emoji are in cmacs's default gowl module set."
  (let ((file (expand-file-name "cmacs/gowl/cmacs-gowl.c" cmacs-emoji-tests--root)))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (should (re-search-forward "\"stickers\",[^\"]*\"emoji\" };" nil t)))))

(ert-deftest cmacs-emoji-test-examples-in-docs ()
  "Every recipe in the examples file appears verbatim in the manual."
  (let ((ex (expand-file-name "etc/cmacs/examples/gowl-emoji-examples.el"
                              cmacs-emoji-tests--root))
        (doc (expand-file-name "doc_org/cmacs/emoji.org" cmacs-emoji-tests--root))
        (recipes nil))
    (skip-unless (and (file-readable-p ex) (file-readable-p doc)))
    (with-temp-buffer
      (insert-file-contents ex)
      (goto-char (point-min))
      (while (re-search-forward "^;;;; .*\n\\(\\(?:(.*\n\\| .*\n\\)+\\)" nil t)
        (push (string-trim (match-string 1)) recipes)))
    (should (>= (length recipes) 4))
    (let ((text (with-temp-buffer (insert-file-contents doc) (buffer-string))))
      (dolist (r recipes)
        (should (string-search r text))))))

;;;; The index, in a child Emacs

(defun cmacs-emoji-tests--child (dir form)
  "Evaluate FORM in a child Emacs whose XDG state and config are in DIR.
Return what FORM returned, read back from its printed form."
  (let* ((emacs (expand-file-name invocation-name invocation-directory))
         (process-environment (append (list (concat "XDG_STATE_HOME=" dir "/state")
                                            (concat "XDG_CONFIG_HOME=" dir "/config"))
                                      process-environment))
         (out (with-temp-buffer
                ;; stdout only, after a marker: a load notice on stderr
                ;; must not be read as the answer.
                (let ((rc (call-process emacs nil (list t nil) nil "-Q" "--batch"
                                        ;; With XDG_CONFIG_HOME moved and
                                        ;; HOME not, the child's emacs
                                        ;; dir would be ~/.emacs.d, and
                                        ;; making it there hides the
                                        ;; person's ~/.config/emacs.
                                        (concat "--init-directory="
                                                (expand-file-name "emacs.d" dir))
                                        "-L" (expand-file-name "lisp/cmacs"
                                                               cmacs-emoji-tests--root)
                                        "--eval"
                                        (format "(progn (require 'cmacs-gowl-emoji) (princ \"\\n@@RESULT@@\") (prin1 %S))"
                                                form))))
                  (unless (zerop rc)
                    (error "Child failed (%s): %s" rc (buffer-string)))
                  (buffer-string)))))
    (car (read-from-string out (+ (string-search "@@RESULT@@" out) 10)))))

(ert-deftest cmacs-emoji-test-index ()
  "Search, tones, groups, your entries and the picker's insert."
  (skip-unless (fboundp 'cmacs-emoji-search))
  (let ((dir (make-temp-file "cmacs-emoji-test" t)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "config/gowl" dir) t)
          (with-temp-file (expand-file-name "config/gowl/emoji.yaml" dir)
            (insert "entries:\n  - {text: '¯\\_(ツ)_/¯', name: shrug, keywords: [kaomoji], group: Kaomoji}\n"
                    "keywords:\n  \"🔥\": [zoomies]\n"))
          (let ((r (cmacs-emoji-tests--child
                    dir
                    '(list :fire (plist-get (car (cmacs-emoji-search "fire" 1)) :text)
                           :zoom (plist-get (car (cmacs-emoji-search "zoomies" 1)) :text)
                           :shrug (plist-get (car (cmacs-emoji-search "kaomoji" 1)) :text)
                           :custom (plist-get (cmacs-emoji-get "shrug") :custom)
                           :dark (cmacs-emoji-apply-tone "👍" 'dark)
                           :named (plist-get (cmacs-emoji-get ":thumbs_up:") :text)
                           :groups (mapcar #'car (cmacs-emoji-groups))
                           :food (length (cmacs-emoji-group "food"))
                           :bad (condition-case e (cmacs-emoji-apply-tone "👍" 'purple)
                                  (error (car e)))
                           ;; The text from the index, not a literal: a
                           ;; literal in the child's argv arrives as raw
                           ;; bytes under a C locale.
                           :inserted (with-temp-buffer
                                       (cmacs-emoji-insert
                                        (plist-get (cmacs-emoji-get "fire") :text))
                                       (buffer-string))
                           :recent (plist-get (car (cmacs-emoji-recent 1)) :text)
                           :problem (cmacs-emoji-problem)))))
            (should (equal (plist-get r :fire) cmacs-emoji-tests--fire))
            (should (equal (plist-get r :zoom) cmacs-emoji-tests--fire))
            (should (equal (plist-get r :shrug) "¯\\_(ツ)_/¯"))
            (should (plist-get r :custom))
            (should (equal (plist-get r :dark) "👍🏿"))
            (should (equal (plist-get r :named) "👍"))
            (should (equal (car (plist-get r :groups)) "smileys"))
            (should (member "kaomoji" (plist-get r :groups)))
            (should (> (plist-get r :food) 50))
            (should (eq (plist-get r :bad) 'error))
            (should (equal (plist-get r :inserted) cmacs-emoji-tests--fire))
            (should (equal (plist-get r :recent) cmacs-emoji-tests--fire))
            (should-not (plist-get r :problem))))
      (delete-directory dir t))))

(ert-deftest cmacs-emoji-test-shared-recents ()
  "A use counted by one process is the first recent emoji of the next,
and the skin tone variable reaches the index without a compositor."
  (skip-unless (fboundp 'cmacs-emoji-search))
  (let ((dir (make-temp-file "cmacs-emoji-test" t)))
    (unwind-protect
        (progn
          (cmacs-emoji-tests--child dir '(cmacs-emoji-note-used "🦉"))
          (let ((r (cmacs-emoji-tests--child
                    dir
                    '(progn
                       (customize-set-variable 'cmacs-gowl-emoji-skin-tone 'medium)
                       (list (plist-get (car (cmacs-emoji-recent 1)) :text)
                             (plist-get (cmacs-emoji-get "waving hand") :text))))))
            (should (equal (car r) "🦉"))
            (should (equal (cadr r) "👋🏽"))))
      (delete-directory dir t))))

(ert-deftest cmacs-emoji-test-tool-registered ()
  "The read-only emoji tool exists, and nothing inserts an emoji."
  (skip-unless (and (fboundp 'cmacs-emoji-search)
                    (require 'cmacs-capability nil t)
                    (require 'cmacs-stickers-tools nil t)))
  (should (cmacs-capability-describe-tool "emoji_search"))
  (should-not (plist-get (cmacs-capability-describe-tool "emoji_search") :destructive))
  (should-not (cmacs-capability-describe-tool "emoji_insert")))

(provide 'cmacs-emoji-tests)

;;; cmacs-emoji-tests.el ends here
