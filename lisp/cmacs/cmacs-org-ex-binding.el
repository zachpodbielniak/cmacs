;;; cmacs-org-ex-binding.el --- Reactive binding system  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Reactive data binding for org-ex widgets.
;;
;; Parses binding directives from widget block properties:
;;   :bind PROPERTY     -- bind widget to a document property
;;   :publish CHANNEL   -- publish widget value changes to a channel
;;   :subscribe CHANNEL -- subscribe widget to a channel
;;
;; Bindings use the C primitives:
;;   `org-ex-binding-create'    -- create a property binding
;;   `org-ex-channel-create'    -- create a named channel
;;   `org-ex-channel-publish'   -- publish a value to a channel
;;
;; GObject bridge:
;;   `gobject-connect'          -- connect to value-changed signals

;;; Code:

(require 'cl-lib)

(declare-function cmacs-org-ex--replace-widget "cmacs-org-ex"
                  (id subtype props width height widget))
(defvar cmacs-org-ex--document)

;;; Channel registry

(defvar-local cmacs-org-ex--channels nil
  "Alist mapping channel name strings to OrgExChannel objects.")

(defvar-local cmacs-org-ex--bindings nil
  "Alist of (ID . OrgExBinding) for the active bindings in this buffer.")

(defvar-local cmacs-org-ex--handlers nil
  "Alist of (ID OBJECT . HANDLER-ID): the signals connected for each widget.")

(defvar-local cmacs-org-ex--reactive-widgets nil
  "Alist of (ID . CONTEXT) for widgets with `:reactive t'.
CONTEXT is a plist (:create-fn FN :props ALIST :width W :height H
:subtype STR :widget W).")

(defvar-local cmacs-org-ex--timers nil
  "Alist of (ID . TIMER) for widgets with `:interval N'.")

(defvar-local cmacs-org-ex--inhibit-notify nil
  "When non-nil, suppress binding notifications to prevent loops.")

;;; Channel management

(defun cmacs-org-ex--get-or-create-channel (name)
  "Return the OrgExChannel for NAME, creating it if needed."
  (or (cdr (assoc name cmacs-org-ex--channels))
      (let ((channel (org-ex-channel-create name)))
        (push (cons name channel) cmacs-org-ex--channels)
        channel)))

;;; Binding setup

(defun cmacs-org-ex--connect (id object signal function)
  "Connect FUNCTION to SIGNAL of OBJECT on behalf of the widget ID.
`cmacs-org-ex--forget-widget' disconnects it again."
  (push (cons id (cons object (gobject-connect object signal function)))
        cmacs-org-ex--handlers))

(defun cmacs-org-ex--disconnect (id)
  "Drop the signal handlers and bindings of the widget ID."
  (dolist (entry (copy-sequence cmacs-org-ex--handlers))
    (when (equal (car entry) id)
      (ignore-errors (gobject-disconnect (cadr entry) (cddr entry)))
      (setq cmacs-org-ex--handlers (delq entry cmacs-org-ex--handlers))))
  (setq cmacs-org-ex--bindings
        (cl-remove id cmacs-org-ex--bindings :key #'car :test #'equal)))

(defun cmacs-org-ex--forget-widget (id)
  "Drop everything that would call back for the widget ID.
That is its signal handlers, its bindings, its reactive entry and its
timer."
  (cmacs-org-ex--disconnect id)
  (when-let* ((timer (alist-get id cmacs-org-ex--timers nil nil #'equal)))
    (cancel-timer timer))
  (setq cmacs-org-ex--timers
        (cl-remove id cmacs-org-ex--timers :key #'car :test #'equal)
        cmacs-org-ex--reactive-widgets
        (cl-remove id cmacs-org-ex--reactive-widgets
                   :key #'car :test #'equal)))

(defun cmacs-org-ex-setup-bindings (document widget props &optional id)
  "Set up bindings for WIDGET registered with DOCUMENT under ID.
PROPS is the alist of (KEY . VALUE) strings from the widget block.
Recognizes :bind, :publish, and :subscribe directives."
  (let ((bind-prop (cdr (assoc "bind" props)))
        (publish-name (cdr (assoc "publish" props)))
        (subscribe-name (cdr (assoc "subscribe" props)))
        (direction (cdr (assoc "direction" props))))
    ;; Property binding.
    (when bind-prop
      (let ((binding (org-ex-binding-create
                      document bind-prop widget
                      (cmacs-org-ex--parse-direction direction))))
        (push (cons id binding) cmacs-org-ex--bindings)))
    ;; Publish: connect widget's value-changed signal to channel.
    (when publish-name
      (let ((channel (cmacs-org-ex--get-or-create-channel
                      publish-name)))
        (cmacs-org-ex--connect
         id widget "value-changed"
         (lambda (&rest _args)
           (unless cmacs-org-ex--inhibit-notify
             (let ((val (gobject-get widget "value")))
               (org-ex-channel-publish
                channel val)))))))
    ;; Subscribe: connect channel's message signal to widget.
    (when subscribe-name
      (let ((channel (cmacs-org-ex--get-or-create-channel
                      subscribe-name)))
        (cmacs-org-ex--connect
         id channel "message"
         (lambda (value)
           (let ((cmacs-org-ex--inhibit-notify t))
             (gobject-set widget "value" value))))))))

(defun cmacs-org-ex--parse-direction (direction-str)
  "Parse DIRECTION-STR into a direction symbol for `org-ex-binding-create'.
Valid values: \"both\", \"to-widget\", \"from-widget\".
Returns nil for the default (bidirectional)."
  (pcase direction-str
    ("to-widget"   'to-widget)
    ("from-widget" 'from-widget)
    ("both"        nil)
    (_             nil)))

;;; Property line change detection

(defun cmacs-org-ex-binding--after-change (beg end _len)
  "Detect #+PROPERTY: line edits between BEG and END.
Notifies the document of property changes so bindings update."
  (when (and (boundp 'cmacs-org-ex-mode)
             cmacs-org-ex-mode
             (not cmacs-org-ex--inhibit-notify)
             (boundp 'cmacs-org-ex--document)
             cmacs-org-ex--document)
    (save-excursion
      (goto-char beg)
      (beginning-of-line)
      (while (< (point) end)
        (when (looking-at
               "^[ \t]*#\\+PROPERTY:[ \t]+\\(\\S-+\\)[ \t]+\\(.+?\\)[ \t]*$")
          (let ((name (match-string-no-properties 1))
                (value (match-string-no-properties 2))
                (cmacs-org-ex--inhibit-notify t))
            (org-ex-document-notify-property-changed
             cmacs-org-ex--document name value)))
        (forward-line 1)))))

;;; Reactive re-evaluation

(defun cmacs-org-ex--reactive-recreate (id)
  "Build the widget ID again and show the result in its place.
When building fails the widget on screen stays as it is."
  (when-let* ((ctx (alist-get id cmacs-org-ex--reactive-widgets
                              nil nil #'equal)))
    (let* ((subtype (plist-get ctx :subtype))
           (width (plist-get ctx :width))
           (height (plist-get ctx :height))
           (old (plist-get ctx :widget))
           ;; The create functions append what they computed ("_output")
           ;; to the list they are given.  Give each build its own.
           (props (cl-remove-if (lambda (p) (string-prefix-p "_" (car p)))
                                (copy-sequence (plist-get ctx :props))))
           (new (condition-case err
                    (funcall (plist-get ctx :create-fn) props width height)
                  (error
                   (message "org-ex: failed to rebuild %s widget: %s"
                            subtype (error-message-string err))
                   nil))))
      (when new
        (plist-put ctx :widget new)
        (cmacs-org-ex--disconnect id)
        (cmacs-org-ex--replace-widget id subtype props width height new)
        (when old
          (ignore-errors (org-ex-widget-teardown old)))
        (cmacs-org-ex-setup-bindings cmacs-org-ex--document new props id)
        (cmacs-org-ex--connect-reactive id props)
        new))))

(defun cmacs-org-ex--connect-reactive (id props)
  "Rebuild the widget ID when its `:subscribe' channel fires.
Does nothing unless PROPS has `:reactive t' and a channel."
  (when-let* ((name (and (cmacs-org-ex--reactive-p props)
                         (cdr (assoc "subscribe" props)))))
    (let ((buffer (current-buffer)))
      (cmacs-org-ex--connect
       id (cmacs-org-ex--get-or-create-channel name) "message"
       (lambda (_value)
         ;; Whoever publishes may be in any buffer.
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (cmacs-org-ex--reactive-recreate id))))))))

(defun cmacs-org-ex--reactive-p (props)
  "Non-nil when PROPS has `:reactive t'."
  (string-equal-ignore-case (or (cdr (assoc "reactive" props)) "") "t"))

(defun cmacs-org-ex-setup-reactive (id widget props create-fn
                                       width height subtype)
  "Set up reactive re-evaluation for widget ID if `:reactive t'.
Also sets up `:interval N' timer polling.
Returns non-nil if reactive was configured."
  (let ((interval (when-let* ((v (cdr (assoc "interval" props))))
                    (string-to-number v)))
        (buffer (current-buffer)))
    (when (or (cmacs-org-ex--reactive-p props) interval)
      (setf (alist-get id cmacs-org-ex--reactive-widgets nil nil #'equal)
            (list :create-fn create-fn :props props
                  :width width :height height
                  :subtype subtype :widget widget))
      (cmacs-org-ex--connect-reactive id props)
      (when-let* ((timer (alist-get id cmacs-org-ex--timers nil nil #'equal)))
        (cancel-timer timer))
      (when (and interval (> interval 0))
        (letrec ((timer
                  (run-with-timer
                   interval interval
                   (lambda ()
                     (if (buffer-live-p buffer)
                         (with-current-buffer buffer
                           (cmacs-org-ex--reactive-recreate id))
                       ;; Killed without its hooks.
                       (cancel-timer timer))))))
          (setf (alist-get id cmacs-org-ex--timers nil nil #'equal) timer)))
      t)))

;;; Teardown

(defun cmacs-org-ex--forget-all-widgets ()
  "Drop the handlers, bindings, reactive entries and timers of this buffer.
The channels stay: code outside the buffer may hold one."
  (dolist (id (cl-remove-duplicates
               (mapcar #'car (append cmacs-org-ex--handlers
                                     cmacs-org-ex--bindings
                                     cmacs-org-ex--timers
                                     cmacs-org-ex--reactive-widgets))
               :test #'equal))
    (cmacs-org-ex--forget-widget id)))

(defun cmacs-org-ex-binding-teardown ()
  "Clean up all bindings, channels, reactive widgets, and timers."
  (cmacs-org-ex--forget-all-widgets)
  (setq cmacs-org-ex--channels nil))

;;; Integration with cmacs-org-ex-mode

(defun cmacs-org-ex-binding--mode-hook ()
  "Set up binding change tracking when `cmacs-org-ex-mode' is enabled."
  (if cmacs-org-ex-mode
      (add-hook 'after-change-functions
                #'cmacs-org-ex-binding--after-change nil t)
    (cmacs-org-ex-binding-teardown)
    (remove-hook 'after-change-functions
                 #'cmacs-org-ex-binding--after-change t)))

(add-hook 'cmacs-org-ex-mode-hook #'cmacs-org-ex-binding--mode-hook)

(provide 'cmacs-org-ex-binding)
;;; cmacs-org-ex-binding.el ends here
