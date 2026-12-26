;;; cmacs-gowl-dashboard.el --- WM config dashboard  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Interactive Org-based dashboard for gowl compositor configuration.
;; Slider widgets start at the running compositor's values (mfact,
;; nmaster, border-width, repeat-rate, repeat-delay) and change them as
;; they are dragged.
;;
;; Usage:
;;   M-x cmacs-gowl-dashboard
;;
;; The dashboard uses org-ex sliders whose block has a `:gowl-property'.
;; `cmacs-gowl-dashboard-connect' connects those in any Org buffer, so
;; the same blocks work in a file of your own.  A slider needs a GTK
;; frame; elsewhere it is drawn as text.

;;; Code:

(require 'cl-lib)

(declare-function gowl-running-p "cmacs-gowl.c" ())
(declare-function gowl-arrange "cmacs-gowl.c" ())
(declare-function gowl-client-info "cmacs-gowl.c" (client))
(declare-function gowl-config-generate-yaml "cmacs-gowl.c" ())
(declare-function gowl-config-get "cmacs-gowl.c" (property))
(declare-function gowl-config-object "cmacs-gowl.c" ())
(declare-function gowl-get-mfact "cmacs-gowl.c" (&optional monitor))
(declare-function gowl-get-nmaster "cmacs-gowl.c" (&optional monitor))
(declare-function gowl-keyboard-repeat-delay "cmacs-gowl.c" ())
(declare-function gowl-keyboard-repeat-rate "cmacs-gowl.c" ())
(declare-function gowl-list-clients "cmacs-gowl.c" (&optional tag))
(declare-function gowl-set-client-border-width "cmacs-gowl.c" (client width))
(declare-function gowl-set-keyboard-repeat-delay "cmacs-gowl.c" (delay))
(declare-function gowl-set-keyboard-repeat-rate "cmacs-gowl.c" (rate))
(declare-function gowl-set-mfact "cmacs-gowl.c" (mfact &optional monitor))
(declare-function gowl-set-nmaster "cmacs-gowl.c" (n &optional monitor))
(declare-function gobject-connect "cmacs-gobject.c" (object signal callback))
(declare-function gobject-get "cmacs-gobject.c" (object property))
(declare-function gobject-set "cmacs-gobject.c" (object property value))
(declare-function org-ex-document-get-widget "cmacs-org-ex.c" (document id))
(declare-function org-ex-widget-gtk-get-widget "cmacs-org-ex.c" (widget))
(declare-function cmacs-org-ex-mode "cmacs-org-ex" (&optional arg))
(defvar cmacs-org-ex--document)
(defvar cmacs-org-ex--widget-ids)

(defgroup cmacs-gowl-dashboard nil
  "WM configuration dashboard."
  :group 'cmacs
  :prefix "cmacs-gowl-dashboard-")

(defvar cmacs-gowl-dashboard--property-setters
  '(("mfact"        . cmacs-gowl-dashboard--set-mfact)
    ("nmaster"       . cmacs-gowl-dashboard--set-nmaster)
    ("border-width"  . cmacs-gowl-dashboard--set-border-width)
    ("repeat-rate"   . cmacs-gowl-dashboard--set-repeat-rate)
    ("repeat-delay"  . cmacs-gowl-dashboard--set-repeat-delay))
  "Alist mapping gowl property names to setter functions.")

(defun cmacs-gowl-dashboard--set-mfact (value)
  "Set mfact to VALUE (float 0.05-0.95)."
  (gowl-set-mfact (/ value 100.0)))

(defun cmacs-gowl-dashboard--set-nmaster (value)
  "Set nmaster to VALUE (integer)."
  (gowl-set-nmaster (round value)))

(defun cmacs-gowl-dashboard--set-border-width (value)
  "Set border width to VALUE pixels, for new windows and the present ones."
  (let ((width (round value)))
    ;; The config is what a window gets its border from as it maps.
    (gobject-set (gowl-config-object) "border-width" width)
    (dolist (client (gowl-list-clients))
      ;; One may close while this runs.
      (ignore-errors
        (let ((info (gowl-client-info client)))
          (unless (or (alist-get 'embedded info) (alist-get 'fullscreen info))
            (gowl-set-client-border-width client width)))))
    (gowl-arrange)))

(defun cmacs-gowl-dashboard--set-repeat-rate (value)
  "Set keyboard repeat rate to VALUE keys/sec."
  (gowl-set-keyboard-repeat-rate (round value)))

(defun cmacs-gowl-dashboard--set-repeat-delay (value)
  "Set keyboard repeat delay to VALUE ms."
  (gowl-set-keyboard-repeat-delay (round value)))

(defun cmacs-gowl-dashboard--apply-property (prop-name value)
  "Apply VALUE to the gowl property PROP-NAME."
  (let ((setter (cdr (assoc prop-name
                             cmacs-gowl-dashboard--property-setters))))
    (when setter
      (funcall setter value))))

(defun cmacs-gowl-dashboard--value (prop-name)
  "The running compositor's value for the slider of PROP-NAME, or nil."
  (ignore-errors
    (pcase prop-name
      ("mfact" (round (* 100 (gowl-get-mfact))))
      ("nmaster" (gowl-get-nmaster))
      ("border-width" (gowl-config-get "border-width"))
      ("repeat-rate" (gowl-keyboard-repeat-rate))
      ("repeat-delay" (gowl-keyboard-repeat-delay)))))

(defun cmacs-gowl-dashboard--moved (prop-name adjustment)
  "The slider of PROP-NAME moved: apply the value of its ADJUSTMENT.
Runs inside a GTK signal, where an error has nobody to reach."
  (condition-case err
      (when (gowl-running-p)
        (cmacs-gowl-dashboard--apply-property
         prop-name (gobject-get adjustment "value")))
    (error (message "gowl dashboard: %s: %s" prop-name
                    (error-message-string err)))))

(defun cmacs-gowl-dashboard-connect ()
  "Make this Org buffer's `:gowl-property' sliders change the compositor.
Return how many were connected: 0 where sliders are drawn as text, on a
frame that is not GTK's."
  (interactive)
  (unless (bound-and-true-p cmacs-org-ex-mode)
    (cmacs-org-ex-mode 1))
  (let ((count 0))
    (pcase-dolist (`(,id . ,overlay) cmacs-org-ex--widget-ids)
      (when-let* (((overlay-buffer overlay))
                  (prop (save-excursion
                          (goto-char (overlay-start overlay))
                          (and (re-search-forward
                                "^[ \t]*:gowl-property[ \t]+\\([^ \t\n]+\\)"
                                (overlay-end overlay) t)
                               (match-string-no-properties 1))))
                  ((assoc prop cmacs-gowl-dashboard--property-setters))
                  ((not (overlay-get overlay 'cmacs-gowl-dashboard)))
                  (adjustment
                   (ignore-errors
                     (gobject-get
                      (org-ex-widget-gtk-get-widget
                       (org-ex-document-get-widget cmacs-org-ex--document id))
                      "adjustment"))))
        (gobject-connect adjustment "value-changed"
                         (lambda (&rest _)
                           (cmacs-gowl-dashboard--moved prop adjustment)))
        ;; Once each, however often this is called.
        (overlay-put overlay 'cmacs-gowl-dashboard t)
        (setq count (1+ count))))
    (when (called-interactively-p 'interactive)
      (message "%d gowl slider%s connected" count (if (= count 1) "" "s")))
    count))

(defun cmacs-gowl-dashboard-config-file ()
  "Return the path of the gowl config of this user.
`$XDG_CONFIG_HOME/gowl/config.yaml', or `~/.config/gowl/config.yaml'
when that variable is unset.  `cmacs-gowl-dashboard-save-yaml' writes
beside it, never to it.

The gowl/ component is not optional: an earlier version passed
XDG_CONFIG_HOME straight to `expand-file-name' as the directory, so
with the variable set --- which is the usual case --- the config
landed at ~/.config/config.yaml, where gowl does not look for it."
  (expand-file-name
   "gowl/config.yaml"
   (or (getenv "XDG_CONFIG_HOME") (expand-file-name "~/.config"))))

(defconst cmacs-gowl-dashboard--not-generated
  "`monitors:', `profiles:', `modules:', the settings of modules and
effects (`animation-*', `tag-transition*', `blur*', `shadow*',
`switcher*', ...), and every comment"
  "What `gowl-config-generate-yaml' does not write, for people to read.")

(defun cmacs-gowl-dashboard--top-level-keys (yaml)
  "The top-level keys of YAML, block-style text, in order."
  (with-temp-buffer
    (insert yaml)
    (goto-char (point-min))
    (let (keys)
      (while (re-search-forward
              "^[\"']?\\([[:alpha:]][[:alnum:]_-]*\\)[\"']?[ \t]*:\\(?:[ \t]\\|$\\)"
              nil t)
        (cl-pushnew (match-string 1) keys :test #'equal))
      (nreverse keys))))

(defun cmacs-gowl-dashboard--missing-keys (yaml)
  "The top-level keys the user's config file has and YAML does not."
  (let ((file (cmacs-gowl-dashboard-config-file))
        ;; gowl reads some keys in either spelling.
        (same (lambda (a b) (equal (subst-char-in-string ?_ ?- a)
                                   (subst-char-in-string ?_ ?- b)))))
    (when (file-readable-p file)
      (cl-set-difference
       (cmacs-gowl-dashboard--top-level-keys
        (with-temp-buffer
          (insert-file-contents file)
          (buffer-string)))
       (cmacs-gowl-dashboard--top-level-keys yaml)
       :test same))))

(defun cmacs-gowl-dashboard-save-yaml ()
  "Write what gowl can say of its running config to config.generated.yaml.
That is beside config.yaml, which is not touched and which gowl goes on
reading: gowl cannot generate all of a config (see the comment at the
top of the file), so the text is for taking parts from.  Asks before
replacing a file an earlier save left."
  (interactive)
  (let* ((yaml (or (gowl-config-generate-yaml)
                   (user-error "Gowl generated no config")))
         (file (expand-file-name
                "config.generated.yaml"
                (file-name-directory (cmacs-gowl-dashboard-config-file))))
         (missing (cmacs-gowl-dashboard--missing-keys yaml))
         (lost (and missing (concat "your config.yaml has these and this does not: "
                                    (mapconcat #'identity missing ", ")))))
    (when (and (file-exists-p file)
               (not (yes-or-no-p (format "%s exists; replace it? "
                                         (abbreviate-file-name file)))))
      (user-error "Nothing was saved"))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (let ((beg (point)))
        (insert "Written by cmacs from the running compositor, "
                (format-time-string "%Y-%m-%d %H:%M") ".\n"
                "gowl does not read this file.  Copy what you want into config.yaml.\n"
                "NOT complete.  Never in here:\n"
                cmacs-gowl-dashboard--not-generated ".\n"
                (if lost (concat "Of those, " lost ".\n") "")
                "`keybinds:' holds every live bind, those Emacs installed included.\n")
        (goto-char beg)
        (while (not (eobp))
          (insert "# ")
          (forward-line 1))
        (insert "\n" yaml)))
    (message "Saved %s; config.yaml is as it was.%s"
             (abbreviate-file-name file)
             (if lost (concat "  Not complete: " lost)
               "  Not complete: see the comment at its top"))
    file))

;;;###autoload
(defun cmacs-gowl-dashboard ()
  "Open the gowl WM configuration dashboard.
Creates an Org buffer with a slider for each of a few compositor
properties, starting at the running value; dragging one changes the
compositor at once.  The changes last until the config is loaded again."
  (interactive)
  (unless (and (fboundp 'gowl-running-p) (gowl-running-p))
    (user-error "Gowl compositor not running"))
  (let ((buf (get-buffer-create "*gowl dashboard*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "#+TITLE: Gowl Dashboard\n")
        (insert "#+ORGEX: t\n\n")
        (dolist (row '("* Layout"
                       ("Master Factor (%)" "mfact" 5 95 55 5)
                       ("Master Count" "nmaster" 1 5 1 1)
                       "* Appearance"
                       ("Border Width" "border-width" 0 10 2 1)
                       "* Input"
                       ("Repeat Rate (keys/sec)" "repeat-rate" 10 50 25 1)
                       ("Repeat Delay (ms)" "repeat-delay" 100 1000 600 50)))
          (if (stringp row)
              (insert row "\n\n")
            (pcase-let ((`(,title ,prop ,min ,max ,default ,step) row))
              (let ((value (or (cmacs-gowl-dashboard--value prop) default)))
                (insert (format "** %s\n\n#+BEGIN_WIDGET slider\n" title)
                        ;; A value set past the usual range stretches it:
                        ;; a slider that cannot show where it is would
                        ;; jump, and apply the jump, when touched.
                        (format ":min %s\n:max %s\n:value %s\n:step %s\n"
                                (min min value) (max max value) value step)
                        (format ":gowl-property %s\n" prop)
                        ":width 400\n:height 40\n#+END_WIDGET\n\n")))))
        (insert "* Actions\n\n")
        (insert "  - [[elisp:(cmacs-gowl-dashboard-save-yaml)][Save Generated Config Beside config.yaml]]\n")
        (insert "  - [[elisp:(cmacs-gowl-reload-config)][Reload Config]]\n"))
      (org-mode)
      ;; Without org-ex the page still has its links.
      (with-demoted-errors "gowl dashboard: %S"
        (cmacs-gowl-dashboard-connect))
      (goto-char (point-min)))
    (switch-to-buffer buf)))

(provide 'cmacs-gowl-dashboard)
;;; cmacs-gowl-dashboard.el ends here
