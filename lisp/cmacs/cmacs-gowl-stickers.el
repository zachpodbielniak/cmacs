;;; cmacs-gowl-stickers.el --- Elisp control of gowl's stickers module -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Under `cmacs --gowl', choosing a sticker from the Super+space menu
;; (or `;name' in its search) runs `sticker-paste ID' in gowl's
;; `stickers' module, which either PASTES the sticker into the window
;; you were in or only COPIES it to the clipboard -- by rules.  This file
;; is where those rules live as Emacs variables; every one is pushed
;; into the module when it changes and at each compositor start.
;;
;;   `cmacs-gowl-stickers-enabled'
;;        t (the default under cmacs) loads the module; nil switches it
;;        off.  Standalone gowl has it off until its config turns it on.
;;
;;   `cmacs-gowl-stickers-paste-mode'
;;        auto   paste everywhere except the copy-only applications
;;        allow  paste ONLY into `cmacs-gowl-stickers-paste-apps'
;;        copy   never paste; always copy
;;   `cmacs-gowl-stickers-copy-only-apps'        the copy-only list,
;;        common terminals by default (gst, st, xterm, Alacritty,
;;        Ghostty, GNOME Terminal, Ptyxis, kitty, foot, WezTerm, ...)
;;   `cmacs-gowl-stickers-copy-only-apps-extra'  added to that list
;;   `cmacs-gowl-stickers-paste-apps'            the `allow' list
;;   `cmacs-gowl-stickers-paste-chord'           Ctrl+V by default
;;   `cmacs-gowl-stickers-paste-chords'          per application
;;   `cmacs-gowl-stickers-restore-clipboard'     put it back after
;;   `cmacs-gowl-stickers-toast-on-copy'         say when it only copied
;;   `cmacs-gowl-stickers-emacs-insert'          Emacs frames get the
;;        sticker inserted into the buffer (cmacs-stickers.el)
;;
;; Entries are globs (`*', `?'), matched case-insensitively against a
;; window's app_id; an X11 window's app_id is its WM_CLASS class.
;;
;; From the window you are in:
;;   M-x cmacs-gowl-stickers-deny-app    this app only gets copies
;;   M-x cmacs-gowl-stickers-allow-app   this app gets pastes
;;   M-x cmacs-gowl-stickers-rule-test   what would happen here, and why
;;
;; etc/cmacs/examples/gowl-stickers-examples.el is a cookbook.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function gowl-running-p "cmacs-gowl.c" ())
(declare-function gowl-run-command "cmacs-gowl.c" (line))
(declare-function gowl-configure-module "cmacs-gowl.c" (module settings))
(declare-function gowl-enable-module "cmacs-gowl.c" (module))
(declare-function gowl-disable-module "cmacs-gowl.c" (module))
(declare-function gowl-focused-client "cmacs-gowl.c" ())
(declare-function gowl-client-info "cmacs-gowl.c" (client))
(declare-function cmacs-stickers-insert "cmacs-stickers" (id &optional buffer))

(defconst cmacs-gowl-stickers--module "stickers"
  "The gowl module's name.")

(defconst cmacs-gowl-stickers-default-copy-only-apps
  '("gst" "st" "st-256color"
    "xterm" "uxterm" "urxvt" "rxvt" "rxvt-unicode"
    "alacritty"
    "com.mitchellh.ghostty" "ghostty"
    "org.gnome.Terminal" "gnome-terminal*"
    "org.gnome.Ptyxis" "ptyxis"
    "org.gnome.Console" "kgx"
    "kitty"
    "foot" "footclient"
    "wezterm" "org.wezfurlong.wezterm"
    "konsole" "org.kde.konsole"
    "xfce4-terminal"
    "tilix" "com.gexperts.Tilix"
    "terminator" "qterminal" "lxterminal" "mate-terminal" "sakura"
    "terminology" "contour" "rio"
    "blackbox" "com.raggesilver.BlackBox"
    "tabby" "hyper" "cool-retro-term" "io.elementary.terminal")
  "The terminals gowl knows, as app_id globs.
The same list as libgowl's `gowl_app_class_default_terminals()', which
gabbrev also uses to pick Ctrl+Shift+V; `cmacs-gowl-stickers-test-
default-terminals-match-gowl' keeps the two equal.  A terminal takes
Ctrl+V as a key, not a paste, and has nowhere to put an image, so by
default a sticker is only copied there.")

(defgroup cmacs-gowl-stickers nil
  "Where gowl's stickers module pastes and where it only copies."
  :group 'cmacs-stickers
  :prefix "cmacs-gowl-stickers-")

(defun cmacs-gowl-stickers--set (sym value)
  "Set SYM to VALUE and push the rules into a running module."
  (set-default sym value)
  (when (and (featurep 'cmacs-gowl-stickers)
             (fboundp 'cmacs-gowl-stickers-apply))
    (cmacs-gowl-stickers-apply)))

(defun cmacs-gowl-stickers--set-enabled (sym value)
  "Set SYM to VALUE and switch a running module on or off to match."
  (set-default sym value)
  (when (and (featurep 'cmacs-gowl-stickers)
             (fboundp 'cmacs-gowl-stickers--running-p)
             (cmacs-gowl-stickers--running-p))
    (condition-case err
        (if value
            (cmacs-gowl-stickers-start)
          (cmacs-gowl-stickers--unbind-key)
          (gowl-disable-module cmacs-gowl-stickers--module))
      (error (message "cmacs-gowl-stickers: %s" (error-message-string err))))))

(defcustom cmacs-gowl-stickers-enabled t
  "Non-nil: gowl's stickers module is on under `cmacs --gowl'.
cmacs loads it by default; nil switches it off, here and in the
Super+space menu (where `;' then says how to turn it back on).
Standalone gowl has it off until `modules.stickers.enabled: true'."
  :type 'boolean
  :set #'cmacs-gowl-stickers--set-enabled)

(defcustom cmacs-gowl-stickers-paste-mode 'auto
  "Where choosing a sticker pastes it, and where it only copies it.
`auto'  paste into every window except `cmacs-gowl-stickers-copy-only-apps'
        and `cmacs-gowl-stickers-copy-only-apps-extra';
`allow' paste only into `cmacs-gowl-stickers-paste-apps', copy elsewhere;
`copy'  never paste: the sticker goes on the clipboard and you paste it."
  :type '(choice (const :tag "Paste, except copy-only apps" auto)
                 (const :tag "Paste only into listed apps" allow)
                 (const :tag "Always only copy" copy))
  :set #'cmacs-gowl-stickers--set)

(defcustom cmacs-gowl-stickers-copy-only-apps
  cmacs-gowl-stickers-default-copy-only-apps
  "Applications a sticker is only copied into, as app_id globs.
The default is the common terminals.  Setting this REPLACES the list;
to add to it, use `cmacs-gowl-stickers-copy-only-apps-extra' instead."
  :type '(repeat string)
  :set #'cmacs-gowl-stickers--set)

(defcustom cmacs-gowl-stickers-copy-only-apps-extra nil
  "More copy-only applications, ADDED to `cmacs-gowl-stickers-copy-only-apps'.
Globs; for example \\='(\"org.libreoffice.*\" \"signal\")."
  :type '(repeat string)
  :set #'cmacs-gowl-stickers--set)

(defcustom cmacs-gowl-stickers-paste-apps nil
  "In `allow' mode, the only applications a sticker is pasted into.
Globs, e.g. \\='(\"im.fluffychat.*\" \"org.mozilla.*\" \"com.discordapp.*\")."
  :type '(repeat string)
  :set #'cmacs-gowl-stickers--set)

(defcustom cmacs-gowl-stickers-paste-chord "ctrl+v"
  "The chord pressed to paste, in gowl's notation."
  :type 'string
  :set #'cmacs-gowl-stickers--set)

(defcustom cmacs-gowl-stickers-paste-chords nil
  "Per-application paste chords: an alist of (GLOB . CHORD).
The first GLOB that matches the window wins over
`cmacs-gowl-stickers-paste-chord'."
  :type '(alist :key-type (string :tag "App glob") :value-type (string :tag "Chord"))
  :set #'cmacs-gowl-stickers--set)

(defcustom cmacs-gowl-stickers-restore-clipboard t
  "Non-nil: after a paste, put back what was on the clipboard before."
  :type 'boolean
  :set #'cmacs-gowl-stickers--set)

(defcustom cmacs-gowl-stickers-toast-on-copy t
  "Non-nil: say so, in a toast, when a sticker was only copied."
  :type 'boolean
  :set #'cmacs-gowl-stickers--set)

(defcustom cmacs-gowl-stickers-emacs-insert t
  "Non-nil: a sticker chosen while an Emacs frame has focus is inserted
into that frame's buffer by `cmacs-stickers-insert' (an Org link in
Org, an image elsewhere).  Nil treats Emacs like any other window."
  :type 'boolean
  :set #'cmacs-gowl-stickers--set)

(defcustom cmacs-gowl-stickers-save-rules t
  "Non-nil: `cmacs-gowl-stickers-allow-app' and `-deny-app' save the
changed list with `customize-save-variable', so it survives a restart."
  :type 'boolean)

(defcustom cmacs-gowl-stickers-key "Super+semicolon"
  "A gowl key that opens the Super+space menu ready for a sticker name.
It runs `menu-filter ;' -- the sticker search with nothing typed yet
\(`:' is the emoji search, `cmacs-gowl-emoji-key').  Nil binds nothing."
  :type '(choice (const :tag "None" nil) string))

;;;; Talking to the module

(defun cmacs-gowl-stickers--running-p ()
  "Non-nil when a gowl compositor is running in this Emacs."
  (and (fboundp 'gowl-running-p) (gowl-running-p)))

(defun cmacs-gowl-stickers--command (line &optional quiet)
  "Run module command LINE; return the text after \"OK \".
An ERROR reply is a `user-error' (with QUIET, nil)."
  (let ((reply (cond ((cmacs-gowl-stickers--running-p) (gowl-run-command line))
                     (quiet nil)
                     (t (user-error "Gowl compositor is not running")))))
    (cond ((null reply)
           (unless quiet (user-error "The gowl stickers module is not loaded")))
          ((string-prefix-p "ERROR" reply)
           (unless quiet (user-error "stickers: %s" (string-trim (substring reply 5)))))
          ((string-prefix-p "OK " reply) (substring reply 3))
          ((equal reply "OK") "")
          (t reply))))

(defun cmacs-gowl-stickers--bool (v)
  "V as the module's \"true\"/\"false\"."
  (if v "true" "false"))

(defun cmacs-gowl-stickers--settings ()
  "The module settings, as the string alist `gowl-configure-module' takes.
Lists go as newline-separated strings, the way gowl's YAML loader
hands a sequence to a module."
  (list (cons "paste-mode" (symbol-name cmacs-gowl-stickers-paste-mode))
        (cons "copy-only-apps"
              (if (null cmacs-gowl-stickers-copy-only-apps)
                  ""
                (string-join cmacs-gowl-stickers-copy-only-apps "\n")))
        (cons "copy-only-apps-extra"
              (string-join cmacs-gowl-stickers-copy-only-apps-extra "\n"))
        (cons "paste-apps" (string-join cmacs-gowl-stickers-paste-apps "\n"))
        (cons "paste-chord" (or cmacs-gowl-stickers-paste-chord ""))
        (cons "paste-chords"
              (mapconcat (lambda (c) (format "%s=%s" (car c) (cdr c)))
                         cmacs-gowl-stickers-paste-chords "\n"))
        (cons "restore-clipboard" (cmacs-gowl-stickers--bool cmacs-gowl-stickers-restore-clipboard))
        (cons "toast-on-copy" (cmacs-gowl-stickers--bool cmacs-gowl-stickers-toast-on-copy))
        (cons "emacs-insert" (cmacs-gowl-stickers--bool cmacs-gowl-stickers-emacs-insert))))

;;;###autoload
(defun cmacs-gowl-stickers-apply ()
  "Push every `cmacs-gowl-stickers-*' rule into the running module."
  (interactive)
  (when (cmacs-gowl-stickers--running-p)
    (condition-case err
        (gowl-configure-module cmacs-gowl-stickers--module
                               (cmacs-gowl-stickers--settings))
      (error (message "cmacs-gowl-stickers: settings failed: %s"
                      (error-message-string err))))
    (when (called-interactively-p 'interactive)
      (message "stickers: rules pushed (%s)" cmacs-gowl-stickers-paste-mode))))

(defun cmacs-gowl-stickers--focused-app ()
  "The focused gowl window's app_id, or nil."
  (when (and (cmacs-gowl-stickers--running-p)
             (fboundp 'gowl-focused-client) (fboundp 'gowl-client-info))
    (let* ((c (ignore-errors (gowl-focused-client)))
           ;; `gowl-client-info' answers an alist, not a plist.
           (id (and c (alist-get 'app-id (ignore-errors (gowl-client-info c))))))
      (and (stringp id) (not (string-empty-p id)) id))))

(defun cmacs-gowl-stickers--check-glob (glob)
  "Return GLOB trimmed, or signal `user-error' when it is empty.
An empty glob would be saved (with `customize-save-variable', so into
custom.el) as a rule that matches nothing, and only be found by
reading the variable."
  (let ((g (and (stringp glob) (string-trim glob))))
    (if (or (null g) (string-empty-p g))
        (user-error "No app_id given")
      g)))

(defun cmacs-gowl-stickers--read-app (prompt)
  "Read an app_id glob with PROMPT, defaulting to the focused window's.
An empty answer with no focused window to default to is refused."
  (let ((here (cmacs-gowl-stickers--focused-app)))
    (cmacs-gowl-stickers--check-glob
     (read-string (if here (format "%s (default %s): " prompt here)
                    (concat prompt ": "))
                  nil nil here))))

(defun cmacs-gowl-stickers--save (sym value)
  "Set SYM to VALUE through its setter, saving it when asked to."
  (if cmacs-gowl-stickers-save-rules
      (customize-save-variable sym value)
    (customize-set-variable sym value)))

;;;###autoload
(defun cmacs-gowl-stickers-deny-app (glob)
  "Make GLOB (an app_id; the focused window's by default) copy-only.
In `allow' mode this removes it from `cmacs-gowl-stickers-paste-apps';
otherwise it adds it to `cmacs-gowl-stickers-copy-only-apps-extra'."
  (interactive (list (cmacs-gowl-stickers--read-app "Only copy stickers into")))
  (setq glob (cmacs-gowl-stickers--check-glob glob))
  (if (eq cmacs-gowl-stickers-paste-mode 'allow)
      (cmacs-gowl-stickers--save 'cmacs-gowl-stickers-paste-apps
                                 (remove glob cmacs-gowl-stickers-paste-apps))
    (cmacs-gowl-stickers--save 'cmacs-gowl-stickers-copy-only-apps-extra
                               (cl-adjoin glob cmacs-gowl-stickers-copy-only-apps-extra
                                          :test #'string=)))
  (message "Stickers are only copied into %s" glob))

;;;###autoload
(defun cmacs-gowl-stickers-allow-app (glob)
  "Let stickers paste into GLOB (an app_id; the focused window's by default).
In `allow' mode this adds it to `cmacs-gowl-stickers-paste-apps';
otherwise it takes it out of both copy-only lists (so to paste into a
terminal, which is copy-only by default, this edits
`cmacs-gowl-stickers-copy-only-apps')."
  (interactive (list (cmacs-gowl-stickers--read-app "Paste stickers into")))
  (setq glob (cmacs-gowl-stickers--check-glob glob))
  (if (eq cmacs-gowl-stickers-paste-mode 'allow)
      (cmacs-gowl-stickers--save 'cmacs-gowl-stickers-paste-apps
                                 (cl-adjoin glob cmacs-gowl-stickers-paste-apps
                                            :test #'string=))
    (when (member glob cmacs-gowl-stickers-copy-only-apps-extra)
      (cmacs-gowl-stickers--save 'cmacs-gowl-stickers-copy-only-apps-extra
                                 (remove glob cmacs-gowl-stickers-copy-only-apps-extra)))
    (when (member glob cmacs-gowl-stickers-copy-only-apps)
      (cmacs-gowl-stickers--save 'cmacs-gowl-stickers-copy-only-apps
                                 (remove glob cmacs-gowl-stickers-copy-only-apps))))
  (message "Stickers paste into %s%s" glob
           (let ((why (ignore-errors (cmacs-gowl-stickers--command
                                      (concat "sticker-rule-test " glob) t))))
             (if (and why (string-prefix-p "copy" why))
                 (format " -- but still copy-only: %s" why)
               ""))))

;;;###autoload
(defun cmacs-gowl-stickers-rule-test (app)
  "Say what choosing a sticker would do in APP (an app_id), and why."
  (interactive (list (cmacs-gowl-stickers--read-app "App id")))
  (message "%s: %s" app (cmacs-gowl-stickers--command
                         (concat "sticker-rule-test " app))))

;;;; Hearing the module

(defvar cmacs-gowl-stickers-pasted-functions nil
  "Called with a sticker id after the module pasted or copied it.
The second argument is `pasted' or `copied'.")

(defun cmacs-gowl-stickers--on-module-event (module text)
  "Handle the stickers MODULE's announcement TEXT."
  (when (equal module cmacs-gowl-stickers--module)
    (cond
     ((string-match "\\`insert-emacs \\(.+\\)\\'" text)
      ;; An Emacs frame had focus: insert into its buffer.  From a
      ;; timer, never in the event handler -- the event arrives inside
      ;; the compositor's dispatch.
      (let ((id (match-string 1 text)))
        (run-at-time 0 nil
                     (lambda ()
                       (condition-case err
                           (progn (require 'cmacs-stickers)
                                  (cmacs-stickers-insert id))
                         (error (message "Sticker: %s" (error-message-string err))))))))
     ((string-match "\\`pasted \\(.+\\)\\'" text)
      (run-hook-with-args 'cmacs-gowl-stickers-pasted-functions
                          (match-string 1 text) 'pasted))
     ((string-match "\\`copied \\([^ ]+\\)" text)
      (run-hook-with-args 'cmacs-gowl-stickers-pasted-functions
                          (match-string 1 text) 'copied)))))

(defun cmacs-gowl-stickers--listen (on)
  "Hear the module's events when ON, else stop."
  (funcall (if on #'add-hook #'remove-hook)
           'cmacs-gowl-module-event-functions
           #'cmacs-gowl-stickers--on-module-event))

(declare-function gowl-add-keybind "cmacs-gowl.c" (key action &optional arg description))
(declare-function gowl-remove-keybind "cmacs-gowl.c" (key))

(defvar cmacs-gowl-stickers--bound-key nil
  "The gowl key `cmacs-gowl-stickers--bind-key' last bound, or nil.")

(defun cmacs-gowl-stickers--unbind-key ()
  "Remove the gowl key `cmacs-gowl-stickers--bind-key' bound, if any."
  (when (and cmacs-gowl-stickers--bound-key (fboundp 'gowl-remove-keybind))
    (ignore-errors (gowl-remove-keybind cmacs-gowl-stickers--bound-key)))
  (setq cmacs-gowl-stickers--bound-key nil))

(defun cmacs-gowl-stickers--bind-key ()
  "Bind `cmacs-gowl-stickers-key' in gowl.
Removes before it adds: the key this bound last time (it may have been
changed since) and any existing bind on the new key -- gowl dispatches
the first matching entry, so every restart or toggle otherwise stacked
another duplicate and a changed key left the old one bound."
  (cmacs-gowl-stickers--unbind-key)
  (when (and cmacs-gowl-stickers-key (fboundp 'gowl-add-keybind))
    (condition-case err
        (progn
          (when (fboundp 'gowl-remove-keybind)
            (gowl-remove-keybind cmacs-gowl-stickers-key))
          (gowl-add-keybind cmacs-gowl-stickers-key 'ipc-command
                            "menu-filter ;" "Search stickers")
          (setq cmacs-gowl-stickers--bound-key cmacs-gowl-stickers-key))
      (error (message "cmacs-gowl-stickers: cannot bind %s: %s"
                      cmacs-gowl-stickers-key (error-message-string err))))))

;;;###autoload
(defun cmacs-gowl-stickers-start ()
  "Load gowl's stickers module if needed and give it these rules.
Idempotent; `cmacs --gowl' calls it at every compositor start."
  (interactive)
  (unless (cmacs-gowl-stickers--running-p)
    (user-error "Gowl compositor is not running"))
  ;; `sticker-status' answers ERROR when loaded but off, nil when not
  ;; loaded at all: either way, enable it.
  (unless (string-prefix-p "OK" (or (gowl-run-command "sticker-status") ""))
    (gowl-enable-module cmacs-gowl-stickers--module))
  (cmacs-gowl-stickers-apply)
  (cmacs-gowl-stickers--listen t)
  (cmacs-gowl-stickers--bind-key))

(defun cmacs-gowl-stickers--on-start ()
  "Configure the stickers module cmacs loaded, and start listening.
Called when the compositor (re)starts.  With `cmacs-gowl-stickers-enabled'
nil, switch it off instead.  A build without the module is reported and
otherwise ignored."
  (condition-case err
      (if cmacs-gowl-stickers-enabled
          (cmacs-gowl-stickers-start)
        (gowl-disable-module cmacs-gowl-stickers--module))
    (error (message "cmacs-gowl-stickers: %s" (error-message-string err)))))

(provide 'cmacs-gowl-stickers)

;;; cmacs-gowl-stickers.el ends here
