;;; cmacs-dbus-shortcuts.el --- xdg-desktop-portal GlobalShortcuts  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Phase 5 GlobalShortcuts portal client.  Lets cmacs register
;; system-wide hotkeys that fire even when emacs isn't focused.
;; Useful for: "capture screenshot to current buffer", "start
;; dictation buffer", "raise emacs to front".
;;
;; Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.GlobalShortcuts.html
;;
;; Every portal call returns a Request object at once and answers later,
;; with a Response signal on that object; the session handle comes in the
;; answer to CreateSession.  A session takes shortcuts once only.  So
;; `cmacs-global-shortcut' notes the shortcut, and when the commands of an
;; init file have all had their say, one new session gets all of them.

;;; Code:

(require 'dbus)

(defvar cmacs-dbus-shortcuts--session nil
  "GlobalShortcuts session object path returned by the portal.")

(defvar cmacs-dbus-shortcuts--registry nil
  "Alist of (SHORTCUT-ID COMMAND DESCRIPTION TRIGGER).")

(defvar cmacs-dbus-shortcuts--timer nil
  "The timer that will bind what is in the registry, or nil.")

(defvar cmacs-dbus-shortcuts--activated nil
  "The registration of the Activated signal, or nil.")

(defvar cmacs-dbus-shortcuts--count 0
  "How many portal tokens were made; each has to be new.")

(defconst cmacs-dbus-shortcuts--bus "org.freedesktop.portal.Desktop")
(defconst cmacs-dbus-shortcuts--path "/org/freedesktop/portal/desktop")
(defconst cmacs-dbus-shortcuts--iface "org.freedesktop.portal.GlobalShortcuts")

(defun cmacs-dbus-shortcuts--token ()
  "A new token for a portal request or session."
  (format "cmacs%d_%d" (emacs-pid)
          (setq cmacs-dbus-shortcuts--count
                (1+ cmacs-dbus-shortcuts--count))))

(defun cmacs-dbus-shortcuts--request (method callback options &rest args)
  "Call METHOD of the portal; CALLBACK gets the results of its answer.
That is an alist of (KEY (VALUE)).  When the portal or the user refuses,
there is a message instead.  ARGS are the arguments before the options,
which are the dictionary entries OPTIONS and the request's token.

The signal is registered first, on the path the portal documents for the
token: the answer may come before the method has returned."
  (let* ((token (cmacs-dbus-shortcuts--token))
         (sender (replace-regexp-in-string
                  "\\." "_" (substring (dbus-get-unique-name :session) 1)))
         (path (format "%s/request/%s/%s" cmacs-dbus-shortcuts--path
                       sender token))
         registration)
    (setq registration
          (dbus-register-signal
           :session cmacs-dbus-shortcuts--bus path
           "org.freedesktop.portal.Request" "Response"
           (lambda (response results)
             (dbus-unregister-object registration)
             (if (eql response 0)
                 (funcall callback results)
               (message "cmacs-global-shortcut: the portal refused %s (%s)"
                        method response)))))
    (apply #'dbus-call-method-asynchronously
           :session cmacs-dbus-shortcuts--bus cmacs-dbus-shortcuts--path
           cmacs-dbus-shortcuts--iface method nil
           (append args
                   `((:array (:dict-entry "handle_token" (:variant ,token))
                             ,@options))))))

(defun cmacs-dbus-shortcuts--close ()
  "Close the session there is; its shortcuts go with it."
  (when cmacs-dbus-shortcuts--session
    (dbus-call-method-asynchronously
     :session cmacs-dbus-shortcuts--bus cmacs-dbus-shortcuts--session
     "org.freedesktop.portal.Session" "Close" nil)
    (setq cmacs-dbus-shortcuts--session nil)))

(defun cmacs-dbus-shortcuts--rebind ()
  "Put every shortcut in the registry in one new session."
  (setq cmacs-dbus-shortcuts--timer nil)
  (cmacs-dbus-shortcuts--close)
  (when cmacs-dbus-shortcuts--registry
    ;; The signal comes from the portal's own object, not the session's.
    (unless cmacs-dbus-shortcuts--activated
      (setq cmacs-dbus-shortcuts--activated
            (dbus-register-signal
             :session cmacs-dbus-shortcuts--bus cmacs-dbus-shortcuts--path
             cmacs-dbus-shortcuts--iface "Activated"
             #'cmacs-dbus-shortcuts--on-activated)))
    (cmacs-dbus-shortcuts--request
     "CreateSession" #'cmacs-dbus-shortcuts--session-created
     `((:dict-entry "session_handle_token"
                    (:variant ,(cmacs-dbus-shortcuts--token)))))))

(defun cmacs-dbus-shortcuts--session-created (results)
  "Bind the shortcuts to the session in RESULTS."
  ;; Two sessions at once would run every command twice.
  (cmacs-dbus-shortcuts--close)
  (setq cmacs-dbus-shortcuts--session
        (car (cadr (assoc "session_handle" results))))
  (cmacs-dbus-shortcuts--request
   "BindShortcuts" #'ignore nil
   :object-path cmacs-dbus-shortcuts--session
   (cons :array
         (mapcar (pcase-lambda (`(,id ,_ ,description ,trigger))
                   `(:struct
                     ,id
                     (:array
                      (:dict-entry "description" (:variant ,description))
                      (:dict-entry "preferred_trigger"
                                   (:variant ,trigger)))))
                 (reverse cmacs-dbus-shortcuts--registry)))
   ""))

(defun cmacs-dbus-shortcuts--schedule ()
  "Bind the registry soon, once for all calls made until then."
  (when (timerp cmacs-dbus-shortcuts--timer)
    (cancel-timer cmacs-dbus-shortcuts--timer))
  (setq cmacs-dbus-shortcuts--timer
        (run-at-time 0.2 nil #'cmacs-dbus-shortcuts--rebind)))

(defun cmacs-dbus-shortcuts--on-activated (session-handle shortcut-id
                                                          &rest _)
  "Portal Activated signal handler -- dispatch to user command."
  (when-let* (((equal session-handle cmacs-dbus-shortcuts--session))
              (cmd (cadr (assoc shortcut-id cmacs-dbus-shortcuts--registry))))
    (cond
     ((commandp cmd) (call-interactively cmd))
     ((functionp cmd) (funcall cmd))
     (t (eval cmd t)))))

;;;###autoload
(defun cmacs-global-shortcut (id description preferred-trigger command)
  "Register ID (a string) as a desktop-wide hotkey running COMMAND.
DESCRIPTION is the human-readable label shown in the
shortcut-binding UI.  PREFERRED-TRIGGER is a portal trigger string
like \"CTRL+ALT+e\".  COMMAND is a function symbol or
callable -- invoked when the user activates the shortcut anywhere
on the desktop, even when Emacs is not focused.

The desktop is asked shortly after, for all shortcuts registered until
then together, and may show a dialog.  A second call with the same ID
replaces the first."
  (setf (alist-get id cmacs-dbus-shortcuts--registry nil nil #'equal)
        (list command description preferred-trigger))
  (cmacs-dbus-shortcuts--schedule))

;;;###autoload
(defun cmacs-global-shortcut-remove (id)
  "Unbind a previously-registered global shortcut by ID."
  (setq cmacs-dbus-shortcuts--registry
        (assoc-delete-all id cmacs-dbus-shortcuts--registry))
  (cmacs-dbus-shortcuts--schedule))

(provide 'cmacs-dbus-shortcuts)
;;; cmacs-dbus-shortcuts.el ends here
