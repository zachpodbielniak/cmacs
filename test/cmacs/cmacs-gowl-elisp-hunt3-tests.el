;;; cmacs-gowl-elisp-hunt3-tests.el --- Third gowl Elisp bug hunt -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Regressions from the 2026-12-26 review of the Elisp half of
;; `cmacs --gowl': embedding, the master swap, the clipboard sync,
;; `cmacs-gowl-app-mode', the dashboard and gabbrev's rewriting.  The C
;; DEFUNs are `cl-letf' stubs, so nothing here needs a compositor.
;;
;; A window is a list (gowl-tests-client INFO), and every lookup hands
;; out a fresh copy, as the DEFUNs do: two wrappers of one window are not
;; `eq'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'cmacs)
(require 'cmacs-gowl)
(require 'cmacs-gowl-app)
(require 'cmacs-gowl-dashboard)
(require 'cmacs-gowl-gabbrev)
(require 'cmacs-gowl-ai-field)
;; Loaded now: the check loads it when first asked, over the stub below.
(require 'cmacs-redact)

(defvar cmacs-gowl-hunt3--windows nil
  "The fake compositor's windows: alists of what `gowl-client-info' says.
With `pid' and `monitor-destroyed' as extras.")

(defvar cmacs-gowl-hunt3--calls nil
  "Calls to the acting DEFUNs, newest first: (NAME ID ARGS...).")

(defun cmacs-gowl-hunt3--client (id)
  "A new wrapper of window ID."
  (list 'client (alist-get 'id (cl-find id cmacs-gowl-hunt3--windows
                                        :key (lambda (w) (alist-get 'id w))))))

(defun cmacs-gowl-hunt3--info (client)
  "What the compositor knows of CLIENT."
  (or (cl-find (cadr client) cmacs-gowl-hunt3--windows
               :key (lambda (w) (alist-get 'id w)))
      (error "Not a GowlClient")))

(defun cmacs-gowl-hunt3--act (name)
  "A stub of the acting DEFUN NAME: refuses a window that is gone."
  (lambda (client &rest args)
    (when (alist-get 'destroyed (cmacs-gowl-hunt3--info client))
      (signal 'error '("window is gone")))
    (push (cons name (cons (cadr client) args)) cmacs-gowl-hunt3--calls)))

(defmacro cmacs-gowl-hunt3--with (windows &rest body)
  "Run BODY with WINDOWS in the fake compositor."
  (declare (indent 1) (debug t))
  `(let ((cmacs-gowl-hunt3--windows ,windows)
         (cmacs-gowl-hunt3--calls nil))
     (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
               ((symbol-function 'gowl-list-clients)
                (lambda (&rest _)
                  (cl-loop for w in cmacs-gowl-hunt3--windows
                           unless (alist-get 'destroyed w)
                           collect (cmacs-gowl-hunt3--client
                                    (alist-get 'id w)))))
               ((symbol-function 'gowl-client-info)
                (lambda (c &rest _) (cmacs-gowl-hunt3--info c)))
               ((symbol-function 'gowl-client-destroyed-p)
                (lambda (c &rest _)
                  (alist-get 'destroyed (cmacs-gowl-hunt3--info c))))
               ((symbol-function 'gowl-client-pid)
                (lambda (c &rest _) (alist-get 'pid (cmacs-gowl-hunt3--info c))))
               ((symbol-function 'gowl-client-staged-p) #'ignore)
               ((symbol-function 'gowl-client-sticky-p) #'ignore)
               ((symbol-function 'gowl-usable-area) #'ignore)
               ((symbol-function 'gowl-gaps-info) #'ignore)
               ((symbol-function 'gowl-list-monitors) #'ignore)
               ((symbol-function 'gowl-arrange) #'ignore)
               ((symbol-function 'gowl-set-client-visible)
                (cmacs-gowl-hunt3--act 'visible))
               ((symbol-function 'gowl-position-embedded)
                (cmacs-gowl-hunt3--act 'position))
               ((symbol-function 'gowl-client-set-geometry)
                (cmacs-gowl-hunt3--act 'geometry))
               ((symbol-function 'gowl-set-client-embedded)
                (cmacs-gowl-hunt3--act 'embedded))
               ((symbol-function 'gowl-set-client-floating)
                (cmacs-gowl-hunt3--act 'floating))
               ((symbol-function 'gowl-set-client-border-width)
                (cmacs-gowl-hunt3--act 'border))
               ((symbol-function 'gowl-reparent-client)
                (cmacs-gowl-hunt3--act 'reparent))
               ((symbol-function 'gowl-move-client)
                (cmacs-gowl-hunt3--act 'move))
               ((symbol-function 'gowl-resize-client)
                (cmacs-gowl-hunt3--act 'resize))
               ((symbol-function 'gowl-close-client)
                (cmacs-gowl-hunt3--act 'close))
               ((symbol-function 'gowl-swap-clients)
                (lambda (a b &rest _)
                  (push (list 'swap (cadr a) (cadr b))
                        cmacs-gowl-hunt3--calls))))
       ,@body)))

(defun cmacs-gowl-hunt3--called (name)
  "The recorded calls to NAME, oldest first."
  (reverse (cl-remove-if-not (lambda (c) (eq (car c) name))
                             cmacs-gowl-hunt3--calls)))

(defun cmacs-gowl-hunt3--embed (name id)
  "A buffer called NAME that embeds window ID."
  (let ((buf (generate-new-buffer name)))
    (with-current-buffer buf
      (setq gowl-embedded-client (cmacs-gowl-hunt3--client id)
            gowl-embedded-client-pid 100))
    buf))

;;;; Embedding

(ert-deftest cmacs-gowl-hunt3-test-embed-closed-window-retired ()
  "An embed whose window closed goes, though its process has another."
  (cmacs-gowl-hunt3--with (list (list '(id . 1) '(pid . 100))
                                (list '(id . 2) '(pid . 100)))
    (let ((a (cmacs-gowl-hunt3--embed " *hunt3-a*" 1))
          (b (cmacs-gowl-hunt3--embed " *hunt3-b*" 2)))
      (unwind-protect
          (progn
            (setf (alist-get 'destroyed (car cmacs-gowl-hunt3--windows)) t)
            (gowl-embed--check-health)
            (should-not (buffer-live-p a))
            (should (buffer-live-p b)))
        (dolist (buf (list a b))
          (when (buffer-live-p buf)
            (with-current-buffer buf (setq gowl-embedded-client nil))
            (kill-buffer buf)))))))

(ert-deftest cmacs-gowl-hunt3-test-embed-error-is-one-clients ()
  "A closed window does not keep the later embeds from being placed."
  (cmacs-gowl-hunt3--with (list (list '(id . 1) '(pid . 100)
                                      '(destroyed . t))
                                (list '(id . 2) '(pid . 100)))
    (let* ((a (cmacs-gowl-hunt3--embed " *hunt3-a*" 1))
           (b (cmacs-gowl-hunt3--embed " *hunt3-b*" 2)))
      (unwind-protect
          (save-window-excursion
            (cl-letf (((symbol-function 'buffer-list)
                       (lambda (&rest _) (list a b)))
                      ;; A batch frame has no place on a screen.
                      ((symbol-function 'window-inside-absolute-pixel-edges)
                       (lambda (&rest _) '(0 0 100 80))))
              ;; Hidden: B is in no window.
              (gowl-embed--on-buffer-change)
              (should (equal '((visible 2 nil))
                             (cmacs-gowl-hunt3--called 'visible)))
              ;; Shown.
              (switch-to-buffer b)
              (gowl-embed--on-buffer-change)
              (should (equal 2 (cadr (car (cmacs-gowl-hunt3--called
                                           'position)))))
              (setq cmacs-gowl-hunt3--calls nil)
              (gowl-embed--adjust-size (selected-frame))
              (should (equal 2 (cadr (car (cmacs-gowl-hunt3--called
                                           'position)))))))
        (dolist (buf (list a b))
          (with-current-buffer buf (setq gowl-embedded-client nil))
          (kill-buffer buf))))))

(ert-deftest cmacs-gowl-hunt3-test-embed-release-one-window ()
  "Releasing one window leaves its process's other embed embedded."
  (cmacs-gowl-hunt3--with (list (list '(id . 1) '(pid . 100))
                                (list '(id . 2) '(pid . 100)))
    (let ((a (cmacs-gowl-hunt3--embed " *hunt3-a*" 1))
          (b (cmacs-gowl-hunt3--embed " *hunt3-b*" 2)))
      (unwind-protect
          (cl-letf (((symbol-function 'gowl-monitor-info)
                     (lambda (&rest _) '((geometry 0 0 1000 800)))))
            (should (gowl-embed--client-has-buffer-p
                     (cmacs-gowl-hunt3--client 1)))
            (cmacs-gowl-embed-release (cmacs-gowl-hunt3--client 1))
            (should-not (buffer-local-value 'gowl-embedded-client a))
            (should (buffer-local-value 'gowl-embedded-client b))
            (should-not (gowl-embed--client-has-buffer-p
                         (cmacs-gowl-hunt3--client 1))))
        (dolist (buf (list a b))
          (with-current-buffer buf (setq gowl-embedded-client nil))
          (kill-buffer buf))))))

(ert-deftest cmacs-gowl-hunt3-test-embed-hooks-without-gowl ()
  "The window hooks ask no compositor that is not running.
They are installed by loading the file, so any graphical session had an
error in *Messages* for each buffer it showed."
  (cl-letf (((symbol-function 'gowl-running-p) #'ignore)
            ((symbol-function 'gowl-usable-area)
             (lambda (&rest _) (error "Gowl compositor not running"))))
    (gowl-embed--on-buffer-change)
    (gowl-embed--adjust-size (selected-frame))))

;;;; The master

(defun cmacs-gowl-hunt3--tiled (id tags x &rest more)
  "A tiled window ID on TAGS, 400 wide at X, with MORE properties."
  (append more (list (cons 'id id) (cons 'tags tags)
                     (list 'geometry x 0 400 800))))

(ert-deftest cmacs-gowl-hunt3-test-swap-master-is-the-visible-one ()
  "The master is the first window tiled in the view, not in the session."
  (cmacs-gowl-hunt3--with
      (list (cmacs-gowl-hunt3--tiled 1 1 0)         ; another tag
            (cmacs-gowl-hunt3--tiled 2 2 1500)      ; another monitor
            (cmacs-gowl-hunt3--tiled 3 2 0 '(floating . t))
            (cmacs-gowl-hunt3--tiled 4 2 0)         ; the master
            (cmacs-gowl-hunt3--tiled 5 2 500))
    (let ((focused 5))
      (cl-letf (((symbol-function 'gowl-monitor-info)
                 (lambda (&rest _) '((geometry 0 0 1000 800) (tags . 2))))
                ((symbol-function 'gowl-focused-client)
                 (lambda (&rest _) (cmacs-gowl-hunt3--client focused))))
        (cmacs-gowl-swap-master)
        (should (equal '((swap 5 4)) (cmacs-gowl-hunt3--called 'swap)))
        ;; On the master, and on a floating window, nothing.
        (setq cmacs-gowl-hunt3--calls nil)
        (dolist (id '(4 3))
          (setq focused id)
          (cmacs-gowl-swap-master))
        (should-not (cmacs-gowl-hunt3--called 'swap))))))

;;;; The clipboard

(ert-deftest cmacs-gowl-hunt3-test-clipboard-sync-leaves-the-owner ()
  "Text copied elsewhere reaches the kill ring and not the clipboard again.
Sent back, it replaced the formatted copy with plain text."
  (let ((kill-ring nil) (kill-ring-yank-pointer nil)
        (cmacs-gowl--clipboard-last nil)
        (save-interprogram-paste-before-kill nil)
        (set nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-clipboard-set)
               (lambda (&rest args) (push args set))))
      (let ((interprogram-cut-function #'cmacs-gowl--interprogram-cut))
        (cmacs-gowl--on-clipboard-changed "copied in firefox")
        (should (equal "copied in firefox" (car kill-ring)))
        (should-not set)
        ;; A kill made here still goes out.
        (kill-new "killed here")
        (should (equal '(("killed here")) set))))))

(ert-deftest cmacs-gowl-hunt3-test-clipboard-sync-from-a-local-buffer ()
  "Turned on or off in a buffer with its own functions, it is still global.
The *clipboard history* buffer has a local `interprogram-cut-function'."
  (let ((cut (default-value 'interprogram-cut-function))
        (paste (default-value 'interprogram-paste-function))
        (cmacs-gowl--saved-interprogram-cut nil)
        (cmacs-gowl--saved-interprogram-paste nil)
        (cmacs-gowl-clipboard-sync-mode nil))
    (unwind-protect
        (cl-letf (((symbol-function 'gowl-running-p) #'ignore)
                  ((symbol-function 'gowl-clipboard-watch) #'ignore)
                  ((symbol-function 'gowl-clipboard-unwatch) #'ignore))
          (setq-default interprogram-cut-function #'ignore
                        interprogram-paste-function #'always)
          (with-temp-buffer
            (setq-local interprogram-cut-function nil
                        interprogram-paste-function nil)
            (cmacs-gowl-clipboard-sync-mode 1)
            (should (eq (default-value 'interprogram-cut-function)
                        #'cmacs-gowl--interprogram-cut))
            (should (eq (default-value 'interprogram-paste-function)
                        #'cmacs-gowl--interprogram-paste))
            (cmacs-gowl-clipboard-sync-mode -1)
            (should (eq (default-value 'interprogram-cut-function) #'ignore))
            (should (eq (default-value 'interprogram-paste-function) #'always))
            ;; The buffer's own are its own.
            (should-not interprogram-cut-function)
            (should-not interprogram-paste-function)))
      (setq-default interprogram-cut-function cut
                    interprogram-paste-function paste))))

;;;; `cmacs-gowl-app-mode'

(ert-deftest cmacs-gowl-hunt3-test-app-mode-makes-buffers ()
  "The mode gives a new window a buffer, places it, and cleans up."
  (cmacs-gowl-hunt3--with
      (list (list '(id . 1) '(pid . 100) '(title . "Hunt3 app"))
            (list '(id . 2) '(pid . 100) '(title . "Hunt3 dialog")
                  '(floating . t))
            (list '(id . 3) (cons 'pid (emacs-pid)) '(title . "Hunt3 frame"))
            (list '(id . 4) '(pid . 100) '(title . "Hunt3 embedded")
                  '(embedded . t)))
    (let ((cmacs-gowl-client-added-functions nil)
          (cmacs-gowl-client-removed-functions nil)
          (cmacs-gowl-app-mode nil)
          (window-size-change-functions nil)
          (window-buffer-change-functions nil)
          (connected nil))
      (cl-letf (((symbol-function 'gowl-list-monitors)
                 (lambda (&rest _) '(mon)))
                ((symbol-function 'gobject-connect)
                 (lambda (object signal &rest _)
                   (push (cons object signal) connected) 7))
                ((symbol-function 'gobject-disconnect)
                 (lambda (object id &rest _)
                   (setq connected (and (not (and (eq object 'mon) (eql id 7)))
                                        connected)))))
        (save-window-excursion
          (unwind-protect
              (progn
                (cmacs-gowl-app-mode 1)
                (should (equal '((mon . "usable-area-changed")) connected))
                (dolist (id '(1 2 3 4))
                  (run-hook-with-args 'cmacs-gowl-client-added-functions
                                      (cmacs-gowl-hunt3--client id)))
                (let ((buf (get-buffer "*gowl: Hunt3 app*")))
                  (should buf)
                  (should-not (get-buffer "*gowl: Hunt3 dialog*"))
                  (should-not (get-buffer "*gowl: Hunt3 frame*"))
                  (should-not (get-buffer "*gowl: Hunt3 embedded*"))
                  ;; Out of the layout, and over its Emacs window.
                  (should (equal '((embedded 1 t))
                                 (cmacs-gowl-hunt3--called 'embedded)))
                  (should (cmacs-gowl-hunt3--called 'geometry))
                  ;; In no window: hidden.
                  (setq cmacs-gowl-hunt3--calls nil)
                  (delete-other-windows)
                  (switch-to-buffer "*scratch*")
                  (cmacs-gowl-app--reconcile-frame (selected-frame))
                  (should (equal '((visible 1 nil))
                                 (cmacs-gowl-hunt3--called 'visible)))
                  ;; Closed by itself: the buffer goes, and closes nothing.
                  (run-hook-with-args 'cmacs-gowl-client-removed-functions
                                      (cmacs-gowl-hunt3--client 1))
                  (should-not (buffer-live-p buf))
                  (should-not (cmacs-gowl-hunt3--called 'close)))
                (cmacs-gowl-app-mode -1)
                (should-not connected)
                (should-not cmacs-gowl-client-added-functions)
                (should-not cmacs-gowl-client-removed-functions))
            (when-let* ((buf (get-buffer "*gowl: Hunt3 app*")))
              (kill-buffer buf))))))))

(ert-deftest cmacs-gowl-hunt3-test-gobject-names-exist ()
  "No gowl Elisp calls a GObject DEFUN this Emacs does not have.
`gobject-signal-connect', behind an `fboundp', made a mode do nothing."
  (skip-unless (fboundp 'gobject-connect))
  (let ((dir (file-name-directory (locate-library "cmacs-gowl.el" t))) bad)
    (dolist (file (directory-files dir t "\\`cmacs-gowl.*\\.el\\'"))
      (with-temp-buffer
        (insert-file-contents file)
        (while (re-search-forward "[('`]\\(gobject-[a-z-]+\\)" nil t)
          (unless (or (fboundp (intern (match-string 1)))
                      (nth 8 (save-excursion (syntax-ppss))))
            (push (match-string 1) bad)))))
    (should-not bad)))

;;;; The dashboard

(defmacro cmacs-gowl-hunt3--with-config (&rest body)
  "Run BODY with a temporary `XDG_CONFIG_HOME', DIR being its gowl/."
  (declare (indent 0) (debug t))
  `(let* ((root (make-temp-file "cmacs-gowl-hunt3" t))
          (dir (expand-file-name "gowl/" root))
          (process-environment (cons (concat "XDG_CONFIG_HOME=" root)
                                     process-environment)))
     (unwind-protect
         (progn (make-directory dir) ,@body)
       (delete-directory root t))))

(ert-deftest cmacs-gowl-hunt3-test-dashboard-save-keeps-config ()
  "Saving never writes config.yaml, and says what the text lacks."
  (cmacs-gowl-hunt3--with-config
    (let ((config (expand-file-name "config.yaml" dir))
          (generated (expand-file-name "config.generated.yaml" dir))
          (mine "# my comment\nmonitors:\n  DP-1: {scale: 2}\nmodules:\n  bar: {}\nmanage-lid: true\n")
          (said nil) (answer nil))
      (with-temp-file config (insert mine))
      (cl-letf (((symbol-function 'gowl-config-generate-yaml)
                 (lambda (&rest _) "mfact: 0.55\nmanage_lid: true\n"))
                ((symbol-function 'message)
                 (lambda (fmt &rest args)
                   (when fmt (push (apply #'format-message fmt args) said))))
                ((symbol-function 'yes-or-no-p) (lambda (&rest _) answer)))
        (cmacs-gowl-dashboard-save-yaml)
        (cl-flet ((text (file) (with-temp-buffer
                                 (insert-file-contents file)
                                 (buffer-string))))
          (should (equal mine (text config)))
          (should (string-match-p "^mfact: 0.55$" (text generated)))
          (should (string-match-p "NOT complete" (text generated)))
          (should (string-match-p "monitors, modules" (text generated)))
          (should (cl-some (lambda (s) (string-match-p "monitors, modules" s))
                           said))
          ;; Everything before the config is a comment.
          (should-not (string-match-p
                       "^[^#\n]" (car (split-string (text generated) "mfact"))))
          ;; The two spellings of one key are one key.
          (should-not (string-match-p "manage-lid" (text generated)))
          ;; An earlier save is replaced only on a yes.
          (with-temp-file generated (insert "earlier"))
          (should-error (cmacs-gowl-dashboard-save-yaml) :type 'user-error)
          (should (equal "earlier" (text generated)))
          (setq answer t)
          (cmacs-gowl-dashboard-save-yaml)
          (should (string-match-p "mfact" (text generated))))))))

(ert-deftest cmacs-gowl-hunt3-test-dashboard-sliders-are-live ()
  "The page's sliders start at the running values and set them.
Org-ex itself is faked here: a slider needs a GTK frame."
  (let ((set nil) (handlers nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-get-mfact) (lambda (&rest _) 0.7))
              ((symbol-function 'gowl-get-nmaster) (lambda (&rest _) 9))
              ((symbol-function 'gowl-config-get) (lambda (&rest _) 3))
              ((symbol-function 'gowl-keyboard-repeat-rate)
               (lambda (&rest _) 31))
              ((symbol-function 'gowl-keyboard-repeat-delay)
               (lambda (&rest _) 250))
              ((symbol-function 'gowl-set-mfact)
               (lambda (v &rest _) (push (list 'mfact v) set)))
              ((symbol-function 'gowl-set-keyboard-repeat-rate)
               (lambda (v &rest _) (push (list 'rate v) set)))
              ((symbol-function 'cmacs-org-ex-mode)
               (lambda (&rest _)
                 (setq-local cmacs-org-ex-mode t
                             cmacs-org-ex--document 'doc
                             cmacs-org-ex--widget-ids nil)
                 (goto-char (point-min))
                 (while (re-search-forward "^#\\+BEGIN_WIDGET" nil t)
                   (let ((beg (match-beginning 0)))
                     (re-search-forward "^#\\+END_WIDGET")
                     (push (cons beg (make-overlay beg (point)))
                           cmacs-org-ex--widget-ids)))))
              ((symbol-function 'org-ex-document-get-widget)
               (lambda (_doc id &rest _) (list 'widget id)))
              ((symbol-function 'org-ex-widget-gtk-get-widget)
               (lambda (w &rest _) (list 'scale (cadr w))))
              ((symbol-function 'gobject-get)
               (lambda (object prop &rest _)
                 (if (equal prop "adjustment") (list 'adj (cadr object))
                   40.0)))
              ((symbol-function 'gobject-connect)
               (lambda (_adj signal fn &rest _)
                 (push (cons signal fn) handlers))))
      (save-window-excursion
        (unwind-protect
            (let ((org-mode-hook nil))
              (cmacs-gowl-dashboard)
              (with-current-buffer "*gowl dashboard*"
                (let ((text (buffer-substring-no-properties
                             (point-min) (point-max))))
                  (dolist (line '(":value 70\n:step 5" ":value 3\n:step 1"
                                  ":value 31\n" ":value 250\n"
                                  ;; Past the slider's range: it stretches.
                                  ":max 9\n:value 9\n"
                                  "(cmacs-gowl-reload-config)"))
                    (should (string-search line text))))
                (should (= 5 (length handlers)))
                (should (cl-every (lambda (h) (equal "value-changed" (car h)))
                                  handlers))
                (mapc (lambda (h) (funcall (cdr h))) handlers)
                (should (member '(mfact 0.4) set))
                (should (member '(rate 40) set))
                ;; Connected once each, however often it is asked for.
                (should (= 0 (cmacs-gowl-dashboard-connect)))))
          (when (get-buffer "*gowl dashboard*")
            (kill-buffer "*gowl dashboard*")))))))

;;;; gabbrev's ;reword and ;fix

(defmacro cmacs-gowl-hunt3--with-rewrite (redact &rest body)
  "Run BODY with a fake model; `cmacs-redact-window' answers REDACT.
MADE and FREED list the sessions, STREAM is the stream's callback,
ANSWERS what gabbrev was told."
  (declare (indent 1) (debug t))
  `(let (made freed stream answers timers)
     (ignore made freed stream answers timers)
     (cl-letf (((symbol-function 'cmacs-redact-window)
                (lambda (&rest args) (and ,redact args)))
               ((symbol-function 'cmacs-ai-make-session)
                (lambda (&rest args) (push args made) (cons 1 2)))
               ((symbol-function 'cmacs-ai-free-session)
                (lambda (pair &rest _) (push pair freed)))
               ((symbol-function 'cmacs-ai-chat-cancel) #'ignore)
               ((symbol-function 'cmacs-ai-chat-stream)
                (lambda (_s _p callback &rest _) (setq stream callback)))
               ((symbol-function 'run-at-time)
                (lambda (secs _repeat fn &rest _)
                  (push (cons secs fn) timers) nil))
               ((symbol-function 'cmacs-gowl-gabbrev--command)
                (lambda (line &rest _) (push line answers))))
       (cl-flet ((rewrite (text)
                   (funcall (cmacs-gowl-gabbrev--ai-function "sys")
                            (cmacs-gowl-gabbrev--make-context
                             :id 5 :app-id "org.example.Chat" :title "Bob"
                             :vars (list (cons "text" text)))))
                 (turn ()
                   (dolist (timer (prog1 timers (setq timers nil)))
                     (when (eql 0 (car timer)) (funcall (cdr timer))))))
         (ignore #'rewrite #'turn)
         ,@body))))

(ert-deftest cmacs-gowl-hunt3-test-reword-asks-the-rules ()
  "Text of a window the rules exclude never reaches a model."
  (cmacs-gowl-hunt3--with-rewrite nil
    (should (eq :async (rewrite "a secret")))
    (should-not made)
    (should (= 1 (length answers)))
    (should (string-match-p "\\`gabbrev-resolve-error 5 .*withheld"
                            (car answers))))
  ;; And a check that cannot be made counts as a no.
  (cmacs-gowl-hunt3--with-rewrite (error "No rules")
    (rewrite "a secret")
    (should-not made)))

(ert-deftest cmacs-gowl-hunt3-test-reword-frees-its-session ()
  "However a rewrite ends, its session is freed once, and not at once."
  (dolist (end '((:end :text "better") (:error "no")))
    (cmacs-gowl-hunt3--with-rewrite t
      (rewrite "text")
      (should (= 1 (length made)))
      (funcall stream '(:delta "bet"))
      (funcall stream end)
      (should-not freed)                ; still inside the callback
      (funcall stream '(:error "late"))
      (turn)
      (should (equal '((1 . 2)) freed))
      (should (= 1 (length answers)))
      (should (string-prefix-p (if (eq (car end) :end) "gabbrev-resolve 5"
                                 "gabbrev-resolve-error 5")
                               (car answers)))))
  ;; The request could not even be started.
  (cmacs-gowl-hunt3--with-rewrite t
    (cl-letf (((symbol-function 'cmacs-ai-chat-stream)
               (lambda (&rest _) (error "No key"))))
      (rewrite "text")
      (turn)
      (should (equal '((1 . 2)) freed))
      (should (= 1 (length answers)))))
  ;; The model never answers.
  (cmacs-gowl-hunt3--with-rewrite t
    (rewrite "text")
    (let ((limit (cl-find-if (lambda (tm) (> (car tm) 0)) timers)))
      (should limit)
      (funcall (cdr limit))
      (turn)
      (should (equal '((1 . 2)) freed))
      (should (= 1 (length answers))))))

(provide 'cmacs-gowl-elisp-hunt3-tests)

;;; cmacs-gowl-elisp-hunt3-tests.el ends here
