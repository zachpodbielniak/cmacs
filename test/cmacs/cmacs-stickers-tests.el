;;; cmacs-stickers-tests.el --- ERT tests for the sticker library  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Three kinds of test:
;;
;;   - The paste rules (cmacs-gowl-stickers.el): the settings alist the
;;     module gets, the live push from each variable's setter, the
;;     allow/deny commands, the `insert-emacs' event.  The compositor is
;;     stubbed: these are about what Lisp sends, not what gowl does with
;;     it (deps/gowl/tests/test-stickers-module.c covers that).
;;   - The library DEFUNs and the manager buffer, in a CHILD Emacs whose
;;     environment names a temporary library: the store reads
;;     $GOWL_STICKER_DIR with C's getenv(), which `setenv' does not
;;     reach, so the only way to point it elsewhere is a fresh process.
;;     The user's own library is never touched.
;;   - Consistency: the Elisp terminal list equals libgowl's, and the
;;     manual shows the examples file's recipes verbatim.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs nil 'noerror)
(eval-and-compile
  (when (fboundp 'cmacs-stickers-collections)
    (require 'cmacs-gowl-stickers)
    (require 'cmacs-stickers)))

(defvar cmacs-gowl-stickers-paste-mode)
(defvar cmacs-gowl-stickers-copy-only-apps)
(defvar cmacs-gowl-stickers-copy-only-apps-extra)
(defvar cmacs-gowl-stickers-paste-apps)
(defvar cmacs-gowl-stickers-paste-chords)
(defvar cmacs-gowl-stickers-save-rules)
(defvar cmacs-gowl-stickers-default-copy-only-apps)

(defconst cmacs-stickers-tests--root
  (expand-file-name "../.." (file-name-directory
                             (or load-file-name buffer-file-name)))
  "The cmacs source tree.")

;; A 2x2 PNG, so the child needs no image tool to make one.
(defconst cmacs-stickers-tests--png
  (base64-decode-string
   "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGP4z8DwH4QZYAwAR8oH+WdZbrcAAAAASUVORK5CYII=")
  "The bytes of a tiny PNG.")

;;;; The paste rules

(defmacro cmacs-stickers-tests--with-rules (&rest body)
  "Run BODY with every rule variable bound to its default."
  (declare (indent 0))
  `(let ((cmacs-gowl-stickers-paste-mode 'auto)
         (cmacs-gowl-stickers-copy-only-apps cmacs-gowl-stickers-default-copy-only-apps)
         (cmacs-gowl-stickers-copy-only-apps-extra nil)
         (cmacs-gowl-stickers-paste-apps nil)
         (cmacs-gowl-stickers-paste-chords nil)
         (cmacs-gowl-stickers-save-rules nil))
     ,@body))

(ert-deftest cmacs-stickers-test-settings-alist ()
  "The module gets dashed keys, newline-joined lists and chord rules."
  (skip-unless (fboundp 'cmacs-gowl-stickers--settings))
  (cmacs-stickers-tests--with-rules
    (let ((cmacs-gowl-stickers-copy-only-apps-extra '("signal" "org.libreoffice.*"))
          (cmacs-gowl-stickers-paste-chords '(("kitty" . "ctrl+shift+v"))))
      (let ((s (cmacs-gowl-stickers--settings)))
        (should (equal (cdr (assoc "paste-mode" s)) "auto"))
        (should (equal (cdr (assoc "copy-only-apps-extra" s))
                       "signal\norg.libreoffice.*"))
        (should (string-match-p "\\`gst\n" (cdr (assoc "copy-only-apps" s))))
        (should (equal (cdr (assoc "paste-chords" s)) "kitty=ctrl+shift+v"))
        (should (equal (cdr (assoc "emacs-insert" s)) "true"))))))

(ert-deftest cmacs-stickers-test-setter-pushes-live ()
  "Setting a rule while gowl runs reconfigures the module at once."
  (skip-unless (fboundp 'cmacs-gowl-stickers-apply))
  (cmacs-stickers-tests--with-rules
    (let ((pushed nil))
      (cl-letf (((symbol-function 'cmacs-gowl-stickers--running-p) (lambda () t))
                ((symbol-function 'gowl-configure-module)
                 (lambda (&rest args) (push args pushed))))
        (customize-set-variable 'cmacs-gowl-stickers-paste-mode 'copy)
        (should pushed)
        (should (equal (car (car pushed)) "stickers"))
        (should (equal (cdr (assoc "paste-mode" (cadr (car pushed)))) "copy"))))))

(ert-deftest cmacs-stickers-test-deny-and-allow ()
  "deny-app adds to the extras; allow-app takes a terminal off the list."
  (skip-unless (fboundp 'cmacs-gowl-stickers-deny-app))
  (cmacs-stickers-tests--with-rules
    (cl-letf (((symbol-function 'cmacs-gowl-stickers--running-p) (lambda () nil)))
      (cmacs-gowl-stickers-deny-app "signal")
      (should (member "signal" cmacs-gowl-stickers-copy-only-apps-extra))
      ;; A default terminal is copy-only; allowing it edits the base list.
      (should (member "kitty" cmacs-gowl-stickers-copy-only-apps))
      (cmacs-gowl-stickers-allow-app "kitty")
      (should-not (member "kitty" cmacs-gowl-stickers-copy-only-apps))
      (cmacs-gowl-stickers-allow-app "signal")
      (should-not (member "signal" cmacs-gowl-stickers-copy-only-apps-extra))
      ;; In allow mode the same commands edit the allow list.
      (let ((cmacs-gowl-stickers-paste-mode 'allow))
        (cmacs-gowl-stickers-allow-app "im.fluffychat.*")
        (should (member "im.fluffychat.*" cmacs-gowl-stickers-paste-apps))
        (cmacs-gowl-stickers-deny-app "im.fluffychat.*")
        (should-not (member "im.fluffychat.*" cmacs-gowl-stickers-paste-apps))))))

(ert-deftest cmacs-stickers-test-insert-emacs-event ()
  "`insert-emacs ID' inserts that sticker, from a timer, not in the event."
  (skip-unless (fboundp 'cmacs-gowl-stickers--on-module-event))
  (let ((inserted nil))
    (cl-letf (((symbol-function 'cmacs-stickers-insert)
               (lambda (&rest args) (push args inserted))))
      (cmacs-gowl-stickers--on-module-event "stickers" "insert-emacs mine/p/a b.png")
      (should-not inserted)
      (cmacs-gowl-stickers--on-module-event "gabbrev" "insert-emacs nope")
      (let ((deadline (+ (float-time) 2)))
        (while (and (null inserted) (< (float-time) deadline))
          (accept-process-output nil 0.05)))
      (should (equal inserted '(("mine/p/a b.png")))))))

;;;; Consistency

(ert-deftest cmacs-stickers-test-default-terminals-match-gowl ()
  "The Elisp copy-only default is libgowl's terminal table, in order."
  (skip-unless (boundp 'cmacs-gowl-stickers-default-copy-only-apps))
  (let* ((file (expand-file-name "deps/gowl/src/core/gowl-app-class.c"
                                 cmacs-stickers-tests--root))
         (c-list nil))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (re-search-forward "default_terminals\\[\\] = {")
      (let ((end (save-excursion (search-forward "NULL") (point))))
        (while (re-search-forward "\"\\([^\"]+\\)\"" end t)
          (push (match-string 1) c-list))))
    (should (equal (nreverse c-list) cmacs-gowl-stickers-default-copy-only-apps))))

(ert-deftest cmacs-stickers-test-examples-in-docs ()
  "Every recipe in the examples file appears verbatim in the manual."
  (let ((ex (expand-file-name "etc/cmacs/examples/gowl-stickers-examples.el"
                              cmacs-stickers-tests--root))
        (doc (expand-file-name "doc_org/cmacs/stickers.org" cmacs-stickers-tests--root))
        (recipes nil))
    (skip-unless (and (file-readable-p ex) (file-readable-p doc)))
    (with-temp-buffer
      (insert-file-contents ex)
      (goto-char (point-min))
      (while (re-search-forward "^;;;; .*\n\\(\\(?:(.*\n\\| .*\n\\)+\\)" nil t)
        (push (string-trim (match-string 1)) recipes)))
    (should (>= (length recipes) 5))
    (let ((text (with-temp-buffer (insert-file-contents doc) (buffer-string))))
      (dolist (r recipes)
        (should (string-search r text))))))

;;;; The library, in a child Emacs

(defun cmacs-stickers-tests--child (dir form)
  "Evaluate FORM in a child Emacs whose sticker library is DIR.
Return what FORM returned, read back from its printed form."
  (let* ((emacs (expand-file-name invocation-name invocation-directory))
         (process-environment (append (list (concat "GOWL_STICKER_DIR=" dir)
                                            "GOWL_STICKER_TRASH=store"
                                            (concat "XDG_STATE_HOME=" dir "/.xdg-state")
                                            (concat "XDG_CACHE_HOME=" dir "/.xdg-cache"))
                                      process-environment))
         (out (with-temp-buffer
                ;; stdout only: a load message on stderr must not be
                ;; read as the answer.  The answer follows a marker.
                (let ((rc (call-process emacs nil (list t nil) nil "-Q" "--batch"
                                        "-L" (expand-file-name "lisp/cmacs"
                                                               cmacs-stickers-tests--root)
                                        "--eval"
                                        (format "(progn (require 'cmacs-stickers) (princ \"\\n@@RESULT@@\") (prin1 %S))"
                                                form))))
                  (unless (zerop rc)
                    (error "Child failed (%s): %s" rc (buffer-string)))
                  (buffer-string)))))
    (car (read-from-string out (+ (string-search "@@RESULT@@" out) 10)))))

(ert-deftest cmacs-stickers-test-library-round-trip ()
  "Create, add, search, retag, favourite and remove, through the DEFUNs."
  (skip-unless (fboundp 'cmacs-stickers-collections))
  (let* ((dir (make-temp-file "cmacs-stickers-test" t))
         (png (expand-file-name "wave.png" dir)))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'binary))
            (write-region cmacs-stickers-tests--png nil png nil 'silent))
          (let ((r (cmacs-stickers-tests--child
                    (expand-file-name "lib" dir)
                    `(let* ((pack (cmacs-stickers-create-pack nil "Waves" "Me"))
                            (id (cmacs-stickers-add-file nil pack ,png nil '("hi" "hello"))))
                       (cmacs-stickers-update id :name "Big wave" :mood "happy")
                       (cmacs-stickers-set-favorite id t)
                       (list :pack pack :id id
                             :found (mapcar (lambda (s) (plist-get s :id))
                                            (cmacs-stickers-search "hello"))
                             :got (cmacs-stickers-get id)
                             :cols (mapcar (lambda (c) (plist-get c :id))
                                           (cmacs-stickers-collections))
                             :removed (cmacs-stickers-remove id)
                             :after (cmacs-stickers-get id))))))
            (should (equal (plist-get r :pack) "waves"))
            (should (equal (plist-get r :id) "mine/waves/wave.png"))
            (should (equal (plist-get r :found) '("mine/waves/wave.png")))
            (should (equal (plist-get (plist-get r :got) :name) "Big wave"))
            (should (equal (plist-get (plist-get r :got) :mood) "happy"))
            (should (equal (plist-get (plist-get r :got) :tags) '("hi" "hello")))
            (should (plist-get (plist-get r :got) :favorite))
            (should (equal (plist-get (plist-get r :got) :mime) "image/png"))
            (should (equal (plist-get r :cols) '("mine")))
            (should (plist-get r :removed))
            (should-not (plist-get r :after))))
      (delete-directory dir t))))

(ert-deftest cmacs-stickers-test-errors-signal ()
  "A bad request signals `error' with the store's own message."
  (skip-unless (fboundp 'cmacs-stickers-collections))
  (let ((dir (make-temp-file "cmacs-stickers-test" t)))
    (unwind-protect
        (let ((r (cmacs-stickers-tests--child
                  dir
                  '(list (condition-case e (cmacs-stickers-add-file nil "nope" "/etc/hostname")
                           (error (cadr e)))
                         (condition-case e (cmacs-stickers-remove "no/such/sticker.png")
                           (error (cadr e)))))))
          (should (equal (car r) "Cannot add the sticker"))
          (should (equal (cadr r) "Cannot remove")))
      (delete-directory dir t))))

(ert-deftest cmacs-stickers-test-manager-renders ()
  "The manager draws collections, packs and a clickable grid."
  (skip-unless (fboundp 'cmacs-stickers-collections))
  (let* ((dir (make-temp-file "cmacs-stickers-test" t))
         (png (expand-file-name "x.png" dir)))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'binary))
            (write-region cmacs-stickers-tests--png nil png nil 'silent))
          (let ((r (cmacs-stickers-tests--child
                    (expand-file-name "lib" dir)
                    `(let ((pack (cmacs-stickers-create-pack nil "Faces")))
                       (cmacs-stickers-add-file nil pack ,png "Smile")
                       (with-temp-buffer
                         (cmacs-stickers-mode)
                         (cmacs-stickers--render)
                         (list :text (buffer-substring-no-properties
                                      (point-min) (point-max))
                               :ids (let (ids (pos (point-min)))
                                      (while (setq pos (next-single-property-change
                                                        pos 'cmacs-stickers-id))
                                        (when-let* ((id (get-text-property pos 'cmacs-stickers-id)))
                                          (cl-pushnew id ids :test #'equal)))
                                      ids)))))))
            (should (string-search "My stickers" (plist-get r :text)))
            (should (string-search "Faces" (plist-get r :text)))
            (should (equal (plist-get r :ids) '("mine/faces/smile.png")))))
      (delete-directory dir t))))

(ert-deftest cmacs-stickers-test-tools-registered ()
  "The brigade tools exist, and none of them pastes into a window."
  (skip-unless (and (fboundp 'cmacs-stickers-collections)
                    (require 'cmacs-capability nil t)
                    (require 'cmacs-stickers-tools nil t)))
  (dolist (name '("sticker_search" "sticker_collections" "sticker_import"))
    (should (cmacs-capability-describe-tool name)))
  (should (plist-get (cmacs-capability-describe-tool "sticker_import") :destructive))
  (should-not (cmacs-capability-describe-tool "sticker_paste")))

(provide 'cmacs-stickers-tests)

;;; cmacs-stickers-tests.el ends here
