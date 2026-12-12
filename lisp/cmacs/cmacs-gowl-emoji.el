;;; cmacs-gowl-emoji.el --- Emoji: gowl's emoji module, and a picker  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Every Unicode emoji, plus your own kaomoji and symbols, from two
;; places that share one history:
;;
;;   - Super+space in `cmacs --gowl': type `:' and a name (`:fire'),
;;     or press `cmacs-gowl-emoji-key' (Super+Ctrl+period) to open the
;;     menu at the emoji search.  Return types the emoji into the
;;     window you were in, through gowl's `emoji' module and gabbrev --
;;     terminals included.  An Emacs frame gets it inserted at point.
;;   - M-x cmacs-emoji-insert in any cmacs (no compositor needed): a
;;     completing-read over the same index, recents first.
;;
;; The index is libgowl's (deps/gowl/src/emoji), reached through the
;; `cmacs-emoji-*' DEFUNs (cmacs/stickers/cmacs-emoji-defuns.c).  Use
;; counts and favourites live in $XDG_STATE_HOME/gowl/emoji-stats.tsv,
;; which the menu, `gowl-emoji' and this file all read and write: an
;; emoji used anywhere comes first everywhere.
;;
;; The module's settings are the variables below, pushed into it when
;; they change and at every compositor start:
;;
;;   `cmacs-gowl-emoji-enabled'        the module on (t) or off
;;   `cmacs-gowl-emoji-skin-tone'      none, light, ..., dark
;;   `cmacs-gowl-emoji-paste-mode'     auto: insert; copy: clipboard only
;;   `cmacs-gowl-emoji-copy-only-apps' app_id globs that only get a copy
;;   `cmacs-gowl-emoji-toast-on-copy'  say so when it only copied
;;   `cmacs-gowl-emoji-emacs-insert'   Emacs frames insert it themselves
;;   `cmacs-gowl-emoji-custom-file'    your entries (emoji.yaml)
;;
;; etc/cmacs/examples/gowl-emoji-examples.el is a cookbook.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function gowl-running-p "cmacs-gowl.c" ())
(declare-function gowl-run-command "cmacs-gowl.c" (line))
(declare-function gowl-configure-module "cmacs-gowl.c" (module settings))
(declare-function gowl-enable-module "cmacs-gowl.c" (module))
(declare-function gowl-disable-module "cmacs-gowl.c" (module))
(declare-function gowl-remove-keybind "cmacs-gowl.c" (key))
(declare-function gowl-focused-client "cmacs-gowl.c" ())
(declare-function gowl-client-info "cmacs-gowl.c" (client))
(declare-function gowl-add-keybind "cmacs-gowl.c" (key action &optional arg description))
(declare-function cmacs-emoji-search "cmacs-emoji-defuns.c" (query &optional limit))
(declare-function cmacs-emoji-recent "cmacs-emoji-defuns.c" (&optional limit))
(declare-function cmacs-emoji-favorites "cmacs-emoji-defuns.c" ())
(declare-function cmacs-emoji-get "cmacs-emoji-defuns.c" (text-or-name))
(declare-function cmacs-emoji-note-used "cmacs-emoji-defuns.c" (text))
(declare-function cmacs-emoji-set-favorite "cmacs-emoji-defuns.c" (text favorite))
(declare-function cmacs-emoji-set-tone "cmacs-emoji-defuns.c" (tone))
(declare-function cmacs-emoji-set-custom-file "cmacs-emoji-defuns.c" (file))
(declare-function cmacs-emoji-reload "cmacs-emoji-defuns.c" ())
(declare-function cmacs-emoji-problem "cmacs-emoji-defuns.c" ())

(defconst cmacs-gowl-emoji--module "emoji"
  "The gowl module's name.")

(defconst cmacs-gowl-emoji-tones
  '(none light medium-light medium medium-dark dark)
  "The skin tones, as `cmacs-gowl-emoji-skin-tone' takes them.")

(defgroup cmacs-gowl-emoji nil
  "Emoji in gowl's Super+space menu and in Emacs."
  :group 'cmacs-stickers
  :prefix "cmacs-gowl-emoji-")

;;;; Settings

(defun cmacs-gowl-emoji--set (sym value)
  "Set SYM to VALUE and push the settings into a running module."
  (set-default sym value)
  (when (and (featurep 'cmacs-gowl-emoji)
             (fboundp 'cmacs-gowl-emoji-apply))
    (cmacs-gowl-emoji-apply)))

(defun cmacs-gowl-emoji--set-enabled (sym value)
  "Set SYM to VALUE and switch a running module on or off to match."
  (set-default sym value)
  (when (and (featurep 'cmacs-gowl-emoji)
             (fboundp 'cmacs-gowl-emoji--running-p)
             (cmacs-gowl-emoji--running-p))
    (condition-case err
        (if value
            (cmacs-gowl-emoji-start)
          (cmacs-gowl-emoji--unbind-key)
          (gowl-disable-module cmacs-gowl-emoji--module))
      (error (message "cmacs-gowl-emoji: %s" (error-message-string err))))))

(defcustom cmacs-gowl-emoji-enabled t
  "Non-nil: gowl's emoji module is on under `cmacs --gowl'.
cmacs loads it by default; nil switches it off, here and in the
Super+space menu (where `:' then says how to turn it back on).
Standalone gowl has it off until `modules.emoji.enabled: true'.
`cmacs-emoji-insert' works either way."
  :type 'boolean
  :set #'cmacs-gowl-emoji--set-enabled)

(defcustom cmacs-gowl-emoji-skin-tone 'none
  "The skin tone toned emoji are shown and inserted in.
One of `none' (the default yellow), `light', `medium-light', `medium',
`medium-dark' or `dark'.  An emoji with no toned forms is unaffected.
It applies to the Super+space menu, the module and `cmacs-emoji-insert'
alike: they share one index."
  :type '(choice (const none) (const light) (const medium-light)
                 (const medium) (const medium-dark) (const dark))
  :set #'cmacs-gowl-emoji--set)

(defcustom cmacs-gowl-emoji-paste-mode 'auto
  "What choosing an emoji in the Super+space menu does.
`auto' types it into the window you were in (through gabbrev: a
text-input commit, or a paste with the right chord -- Ctrl+Shift+V in a
terminal), copying only for `cmacs-gowl-emoji-copy-only-apps'; `copy'
only ever puts it on the clipboard."
  :type '(choice (const :tag "Insert, except copy-only apps" auto)
                 (const :tag "Always only copy" copy))
  :set #'cmacs-gowl-emoji--set)

(defcustom cmacs-gowl-emoji-copy-only-apps nil
  "Applications an emoji is only copied into, as app_id globs.
Empty by default: an emoji is text, and terminals take it as well as
anything.  For example \\='(\"org.libreoffice.*\")."
  :type '(repeat string)
  :set #'cmacs-gowl-emoji--set)

(defcustom cmacs-gowl-emoji-toast-on-copy t
  "Non-nil: say so, in a toast, when an emoji was only copied."
  :type 'boolean
  :set #'cmacs-gowl-emoji--set)

(defcustom cmacs-gowl-emoji-emacs-insert t
  "Non-nil: an emoji chosen while an Emacs frame has focus is inserted at
point by Emacs itself.  Nil treats Emacs like any other window."
  :type 'boolean
  :set #'cmacs-gowl-emoji--set)

(defcustom cmacs-gowl-emoji-custom-file nil
  "Your own emoji entries and extra keywords, a YAML file.
Nil is $XDG_CONFIG_HOME/gowl/emoji.yaml, the file standalone gowl reads
too.  See `cmacs-gowl-emoji-edit-custom-file' and the manual for its
shape (entries: and keywords:)."
  :type '(choice (const :tag "Default" nil) file)
  :set #'cmacs-gowl-emoji--set)

(defcustom cmacs-gowl-emoji-key "Super+Ctrl+period"
  "A gowl key that opens the Super+space menu ready for an emoji name.
It runs `menu-filter :' -- the emoji search with nothing typed yet,
which shows the emoji used last.  Nil binds nothing."
  :type '(choice (const :tag "None" nil) string))

(defcustom cmacs-gowl-emoji-save-rules t
  "Non-nil: `cmacs-gowl-emoji-deny-app' and `-allow-app' save the changed
list with `customize-save-variable', so it survives a restart."
  :type 'boolean)

;;;; Talking to the module

(defun cmacs-gowl-emoji--running-p ()
  "Non-nil when a gowl compositor is running in this Emacs."
  (and (fboundp 'gowl-running-p) (gowl-running-p)))

(defun cmacs-gowl-emoji--command (line &optional quiet)
  "Run module command LINE; return the text after \"OK \".
An ERROR reply is a `user-error' (with QUIET, nil)."
  (let ((reply (cond ((cmacs-gowl-emoji--running-p) (gowl-run-command line))
                     (quiet nil)
                     (t (user-error "Gowl compositor is not running")))))
    (cond ((null reply)
           (unless quiet (user-error "The gowl emoji module is not loaded")))
          ((string-prefix-p "ERROR" reply)
           (unless quiet (user-error "emoji: %s" (string-trim (substring reply 5)))))
          ((string-prefix-p "OK " reply) (substring reply 3))
          ((equal reply "OK") "")
          (t reply))))

(defun cmacs-gowl-emoji--bool (v)
  "V as the module's \"true\"/\"false\"."
  (if v "true" "false"))

(defun cmacs-gowl-emoji--settings ()
  "The module settings, as the string alist `gowl-configure-module' takes.
Lists go as newline-separated strings, the way gowl's YAML loader
hands a sequence to a module."
  (list (cons "skin-tone" (symbol-name (or cmacs-gowl-emoji-skin-tone 'none)))
        (cons "paste-mode" (symbol-name cmacs-gowl-emoji-paste-mode))
        (cons "copy-only-apps" (string-join cmacs-gowl-emoji-copy-only-apps "\n"))
        (cons "toast-on-copy" (cmacs-gowl-emoji--bool cmacs-gowl-emoji-toast-on-copy))
        (cons "emacs-insert" (cmacs-gowl-emoji--bool cmacs-gowl-emoji-emacs-insert))
        (cons "custom-file" (if cmacs-gowl-emoji-custom-file
                                (expand-file-name cmacs-gowl-emoji-custom-file)
                              ""))))

(defun cmacs-gowl-emoji--apply-index ()
  "Give the shared index the tone and custom file, with no compositor too."
  (when (fboundp 'cmacs-emoji-set-tone)
    (condition-case err
        (progn
          (cmacs-emoji-set-tone (or cmacs-gowl-emoji-skin-tone 'none))
          (cmacs-emoji-set-custom-file cmacs-gowl-emoji-custom-file))
      (error (message "cmacs-gowl-emoji: %s" (error-message-string err))))))

;;;###autoload
(defun cmacs-gowl-emoji-apply ()
  "Push every `cmacs-gowl-emoji-*' setting into the index and the module."
  (interactive)
  (cmacs-gowl-emoji--apply-index)
  (when (cmacs-gowl-emoji--running-p)
    (condition-case err
        (gowl-configure-module cmacs-gowl-emoji--module
                               (cmacs-gowl-emoji--settings))
      (error (message "cmacs-gowl-emoji: settings failed: %s"
                      (error-message-string err)))))
  (when (called-interactively-p 'interactive)
    (message "emoji: settings pushed (tone %s, %s)"
             cmacs-gowl-emoji-skin-tone cmacs-gowl-emoji-paste-mode)))

(defun cmacs-gowl-emoji--focused-app ()
  "The focused gowl window's app_id, or nil."
  (when (and (cmacs-gowl-emoji--running-p)
             (fboundp 'gowl-focused-client) (fboundp 'gowl-client-info))
    (let* ((c (ignore-errors (gowl-focused-client)))
           ;; `gowl-client-info' answers an alist, not a plist.
           (id (and c (alist-get 'app-id (ignore-errors (gowl-client-info c))))))
      (and (stringp id) (not (string-empty-p id)) id))))

(defun cmacs-gowl-emoji--check-glob (glob)
  "Return GLOB trimmed, or signal `user-error' when it is empty.
An empty glob would be saved (with `customize-save-variable', so into
custom.el) as a rule that matches nothing, and only be found by
reading the variable."
  (let ((g (and (stringp glob) (string-trim glob))))
    (if (or (null g) (string-empty-p g))
        (user-error "No app_id given")
      g)))

(defun cmacs-gowl-emoji--read-app (prompt)
  "Read an app_id glob with PROMPT, defaulting to the focused window's.
An empty answer with no focused window to default to is refused."
  (let ((here (cmacs-gowl-emoji--focused-app)))
    (cmacs-gowl-emoji--check-glob
     (read-string (if here (format "%s (default %s): " prompt here)
                    (concat prompt ": "))
                  nil nil here))))

(defun cmacs-gowl-emoji--save (sym value)
  "Set SYM to VALUE through its setter, saving it when asked to."
  (if cmacs-gowl-emoji-save-rules
      (customize-save-variable sym value)
    (customize-set-variable sym value)))

;;;###autoload
(defun cmacs-gowl-emoji-deny-app (glob)
  "Only copy emoji into GLOB (an app_id; the focused window's by default)."
  (interactive (list (cmacs-gowl-emoji--read-app "Only copy emoji into")))
  (setq glob (cmacs-gowl-emoji--check-glob glob))
  (cmacs-gowl-emoji--save 'cmacs-gowl-emoji-copy-only-apps
                          (cl-adjoin glob cmacs-gowl-emoji-copy-only-apps
                                     :test #'string=))
  (message "Emoji are only copied into %s" glob))

;;;###autoload
(defun cmacs-gowl-emoji-allow-app (glob)
  "Type emoji into GLOB again (take it out of the copy-only list)."
  (interactive (list (cmacs-gowl-emoji--read-app "Type emoji into")))
  (setq glob (cmacs-gowl-emoji--check-glob glob))
  (cmacs-gowl-emoji--save 'cmacs-gowl-emoji-copy-only-apps
                          (remove glob cmacs-gowl-emoji-copy-only-apps))
  (message "Emoji are typed into %s" glob))

;;;###autoload
(defun cmacs-gowl-emoji-rule-test (app)
  "Say what choosing an emoji would do in APP (an app_id), and why."
  (interactive (list (cmacs-gowl-emoji--read-app "App id")))
  (message "%s: %s" app (cmacs-gowl-emoji--command
                         (concat "emoji-rule-test " app))))

;;;; The picker (no compositor needed)

(defun cmacs-emoji--ready ()
  "Signal unless this build has the emoji index."
  (unless (fboundp 'cmacs-emoji-search)
    (user-error "This cmacs was built without --with-cmacs-stickers")))

(defun cmacs-emoji--candidates ()
  "Completion candidates: recents, then favourites, then every emoji.
Each is \"TEXT  NAME\" with the keywords after it, dimmed, so any
completion style matches a keyword too; the plist rides on the string
as `cmacs-emoji'."
  (let ((seen (make-hash-table :test #'equal))
        (out nil))
    (dolist (e (append (cmacs-emoji-recent 30) (cmacs-emoji-favorites)
                       (cmacs-emoji-search "")))
      (let ((base (plist-get e :base)))
        (unless (gethash base seen)
          (puthash base t seen)
          (push (propertize
                 (concat (plist-get e :text) "  " (plist-get e :name)
                         (if (plist-get e :keywords)
                             (propertize
                              (concat "  " (string-join (plist-get e :keywords) " "))
                              'face 'shadow)
                           ""))
                 'cmacs-emoji e)
                out))))
    (nreverse out)))

(defun cmacs-emoji--annotate (cand)
  "The group of CAND, and a star for a favourite."
  (let ((e (get-text-property 0 'cmacs-emoji cand)))
    (when e
      (concat (if (plist-get e :favorite) "  ★" "")
              (propertize (concat "  " (plist-get e :group)) 'face
                          'completions-annotations)))))

(defun cmacs-emoji--read (prompt)
  "Read an emoji with PROMPT; return its plist."
  (cmacs-emoji--ready)
  (let* ((cands (cmacs-emoji--candidates))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      '(metadata (category . cmacs-emoji)
                                 (display-sort-function . identity)
                                 (cycle-sort-function . identity)
                                 (annotation-function . cmacs-emoji--annotate))
                    (complete-with-action action cands string pred))))
         (choice (completing-read prompt table nil t))
         (hit (cl-find choice cands :test #'string=)))
    (or (and hit (get-text-property 0 'cmacs-emoji hit))
        (cmacs-emoji-get choice)
        (user-error "No emoji `%s'" choice))))

;;;###autoload
(defun cmacs-emoji-insert (emoji)
  "Insert EMOJI at point, and count the use where gowl's menu sees it.
Interactively, pick it: the ones you used last (in Emacs, the gowl
menu or `gowl-emoji') come first, then favourites, then every emoji
in Unicode's order; names and keywords both match.  The text is in
`cmacs-gowl-emoji-skin-tone'."
  (interactive (list (plist-get (cmacs-emoji--read "Emoji: ") :text)))
  (barf-if-buffer-read-only)
  (insert emoji)
  (cmacs-emoji-note-used emoji))

;;;###autoload
(defun cmacs-emoji-copy (emoji)
  "Put EMOJI on the kill ring (and so the clipboard), counting the use."
  (interactive (list (plist-get (cmacs-emoji--read "Copy emoji: ") :text)))
  (kill-new emoji)
  (cmacs-emoji-note-used emoji)
  (message "Copied %s" emoji))

;;;###autoload
(defun cmacs-emoji-toggle-favorite (emoji)
  "Mark EMOJI a favourite, or unmark it."
  (interactive (list (cmacs-emoji--read "Favourite emoji: ")))
  (let ((on (not (plist-get emoji :favorite))))
    (cmacs-emoji-set-favorite (plist-get emoji :text) on)
    (message "%s %s" (plist-get emoji :text)
             (if on "is a favourite" "is no longer a favourite"))))

;;;###autoload
(defun cmacs-gowl-emoji-edit-custom-file ()
  "Visit your emoji.yaml, with an example when it does not exist yet."
  (interactive)
  (let ((file (or (and cmacs-gowl-emoji-custom-file
                       (expand-file-name cmacs-gowl-emoji-custom-file))
                  (expand-file-name "gowl/emoji.yaml"
                                    (or (getenv "XDG_CONFIG_HOME")
                                        "~/.config")))))
    (find-file file)
    (when (= (buffer-size) 0)
      (insert "# Your own emoji: gowl's Super+space `:' search, `gowl-emoji'\n"
              "# and M-x cmacs-emoji-insert all read this.  Saved changes are\n"
              "# picked up within a second.  Single quotes keep a backslash.\n"
              "entries:\n"
              "  - text: '¯\\_(ツ)_/¯'\n"
              "    name: shrug\n"
              "    keywords: [kaomoji, whatever]\n"
              "    group: Kaomoji\n"
              "keywords:\n"
              "  \"🔥\": [blazing]\n"))))

;;;###autoload
(defun cmacs-gowl-emoji-doctor ()
  "Say what is wrong with your emoji.yaml, if anything."
  (interactive)
  (cmacs-emoji--ready)
  (let ((p (or (cmacs-emoji-reload) (cmacs-emoji-problem))))
    (message "%s" (or p "emoji.yaml: no problem"))))

;;;; Hearing the module

(defvar cmacs-gowl-emoji-inserted-functions nil
  "Called with the emoji text after the module inserted or copied it.
The second argument is `inserted', `copied' or `emacs'.")

(defun cmacs-gowl-emoji--insert-here (text)
  "Insert TEXT at point in the selected window, from a timer."
  (condition-case err
      (with-selected-window (selected-window)
        (barf-if-buffer-read-only)
        (insert text))
    (error (message "Emoji: %s" (error-message-string err)))))

(defun cmacs-gowl-emoji--on-module-event (module text)
  "Handle the emoji MODULE's announcement TEXT.
The emoji text is always last, and may hold spaces (a kaomoji)."
  (when (equal module cmacs-gowl-emoji--module)
    (cond
     ((string-match "\\`insert-emacs \\(.+\\)\\'" text)
      ;; An Emacs frame had focus: insert at point.  From a timer, never
      ;; in the event handler -- the event arrives inside the
      ;; compositor's dispatch.  The module already counted the use.
      (let ((emoji (match-string 1 text)))
        (run-at-time 0 nil #'cmacs-gowl-emoji--insert-here emoji)
        (run-hook-with-args 'cmacs-gowl-emoji-inserted-functions emoji 'emacs)))
     ((string-match "\\`inserted \\(.+\\)\\'" text)
      (run-hook-with-args 'cmacs-gowl-emoji-inserted-functions
                          (match-string 1 text) 'inserted))
     ((string-match "\\`copied \\(.+\\)\\'" text)
      (run-hook-with-args 'cmacs-gowl-emoji-inserted-functions
                          (match-string 1 text) 'copied)))))

(defun cmacs-gowl-emoji--listen (on)
  "Hear the module's events when ON, else stop."
  (funcall (if on #'add-hook #'remove-hook)
           'cmacs-gowl-module-event-functions
           #'cmacs-gowl-emoji--on-module-event))

(defvar cmacs-gowl-emoji--bound-key nil
  "The gowl key `cmacs-gowl-emoji--bind-key' last bound, or nil.")

(defun cmacs-gowl-emoji--unbind-key ()
  "Remove the gowl key `cmacs-gowl-emoji--bind-key' bound, if any."
  (when (and cmacs-gowl-emoji--bound-key (fboundp 'gowl-remove-keybind))
    (ignore-errors (gowl-remove-keybind cmacs-gowl-emoji--bound-key)))
  (setq cmacs-gowl-emoji--bound-key nil))

(defun cmacs-gowl-emoji--bind-key ()
  "Bind `cmacs-gowl-emoji-key' in gowl.
Removes before it adds: the key this bound last time (it may have been
changed since) and any existing bind on the new key -- gowl dispatches
the first matching entry, so every restart or toggle otherwise stacked
another duplicate and a changed key left the old one bound."
  (cmacs-gowl-emoji--unbind-key)
  (when (and cmacs-gowl-emoji-key (fboundp 'gowl-add-keybind))
    (condition-case err
        (progn
          (when (fboundp 'gowl-remove-keybind)
            (gowl-remove-keybind cmacs-gowl-emoji-key))
          (gowl-add-keybind cmacs-gowl-emoji-key 'ipc-command
                            "menu-filter :" "Search emoji")
          (setq cmacs-gowl-emoji--bound-key cmacs-gowl-emoji-key))
      (error (message "cmacs-gowl-emoji: cannot bind %s: %s"
                      cmacs-gowl-emoji-key (error-message-string err))))))

;;;###autoload
(defun cmacs-gowl-emoji-start ()
  "Load gowl's emoji module if needed and give it these settings.
Idempotent; `cmacs --gowl' calls it at every compositor start."
  (interactive)
  (unless (cmacs-gowl-emoji--running-p)
    (user-error "Gowl compositor is not running"))
  ;; `emoji-status' answers ERROR when loaded but off, nil when not
  ;; loaded at all: either way, enable it.
  (unless (string-prefix-p "OK" (or (gowl-run-command "emoji-status") ""))
    (gowl-enable-module cmacs-gowl-emoji--module))
  (cmacs-gowl-emoji-apply)
  (cmacs-gowl-emoji--listen t)
  (cmacs-gowl-emoji--bind-key))

(defun cmacs-gowl-emoji--on-start ()
  "Configure the emoji module cmacs loaded, and start listening.
Called when the compositor (re)starts.  With `cmacs-gowl-emoji-enabled'
nil, switch it off instead.  A build without the module is reported and
otherwise ignored."
  (condition-case err
      (if cmacs-gowl-emoji-enabled
          (cmacs-gowl-emoji-start)
        (gowl-disable-module cmacs-gowl-emoji--module))
    (error (message "cmacs-gowl-emoji: %s" (error-message-string err)))))

;; The index's tone and file follow the variables from the start, with
;; or without a compositor.
(cmacs-gowl-emoji--apply-index)

(provide 'cmacs-gowl-emoji)

;;; cmacs-gowl-emoji.el ends here
