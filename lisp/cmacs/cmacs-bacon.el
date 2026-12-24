;;; cmacs-bacon.el --- Bacon shell mode  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Elisp interface for the Bacon shell, a Unix shell with integrated
;; C scripting via Crispy.
;;
;; C primitives available (for programmatic use from elisp):
;;   `bacon-start'       -- create and start a BaconShell
;;   `bacon-stop'        -- destroy the BaconShell
;;   `bacon-eval'        -- execute a command string, returns (RC . OUTPUT)
;;   `bacon-eval-c'      -- execute a C code block, returns (RC . OUTPUT)
;;   `bacon-complete'    -- get completion candidates
;;   `bacon-environment' -- get shell environment as alist
;;   `bacon-source'      -- source a file
;;   `bacon-alias'       -- get or set an alias
;;   `bacon-running-p'   -- check if shell is running
;;   `bacon-get-prompt'  -- get configured prompt string
;;
;; Interactive use:
;;   `M-x bacon'         -- open a Bacon shell in vterm
;;
;; From the bacon shell, use the `cmacsgi` builtin (GI over D-Bus):
;;   cmacsgi eval "(+ 1 2)"
;;   cmacsgi find-file /tmp/foo.txt
;;   cmacsgi message "hello from bacon"
;;   cmacsgi require GLib 2.0
;;   cmacsgi call GLib get_user_name
;;   cmacsgi list GLib

;;; Code:

;; Declare vterm variables as special so `let' bindings work
;; correctly under lexical-binding even before vterm is loaded.
(defvar vterm-shell)
(defvar vterm-buffer-name)
(declare-function vterm "ext:vterm" (&optional arg))

(defgroup bacon nil
  "Bacon shell integration."
  :group 'cmacs
  :prefix "bacon-")

(defcustom bacon-buffer-name "*bacon*"
  "Name of the Bacon shell buffer."
  :type 'string
  :group 'bacon)

(defcustom bacon-shell-program
  (expand-file-name invocation-name invocation-directory)
  "Path to the bacon shell binary.
By default, this is the CMacs binary itself (invoked with --bacon)."
  :type 'string
  :group 'bacon)

(defvar bacon--module-dir
  (expand-file-name "../../cmacs/bacon/modules/"
                    (file-name-directory
                     (or load-file-name
                         (locate-library "cmacs-bacon")
                         default-directory)))
  "Directory containing CMacs bacon modules.")

;;; Interactive shell via vterm

;;;###autoload
(defun bacon ()
  "Open (or switch to) the Bacon shell in a vterm buffer.
Sets up a socketpair for IPC between CMacs and the bacon child,
then launches `cmacs --bacon' in vterm.  The cmacsgi builtin in
the child uses this socketpair to call back into CMacs."
  (interactive)
  (let ((buf (get-buffer bacon-buffer-name)))
    (if (and buf (get-buffer-process buf))
        ;; The one connection there is belongs to the shell in it.
        (pop-to-buffer buf)
      (when buf
        (kill-buffer buf))
      (bacon--spawn))))

(defun bacon--spawn ()
  "Start a Bacon shell in a new vterm buffer, connected to this Emacs."
  (require 'vterm)
  ;; Also start D-Bus for external tools that want to reach us.
  (let ((dbus-name (cmacs-dbus-start)))
    (setenv "CMACS_DBUS_NAME" dbus-name))
  ;; Point cmacsgi module dir for the child shell to load.
  (let ((module-dir (file-name-directory
                     (expand-file-name "cmacs_gi.so" bacon--module-dir))))
    (when (file-directory-p module-dir)
      (setenv "CMACS_MODULE_DIR" module-dir)))
  ;; Create socketpair for IPC.  bacon-ipc-start returns the
  ;; child-side fd number; the parent side is already watching
  ;; it on the CMacs GMainContext.  The number means something to this
  ;; child only, so no later one gets to see it.
  (let* ((child-fd (bacon-ipc-start))
         (process-environment (cons (format "CMACS_IPC_FD=%d" child-fd)
                                    process-environment))
         (vterm-buffer-name bacon-buffer-name)
         (vterm-shell (format "%s --bacon" bacon-shell-program)))
    (vterm))
  ;; The child has forked and holds its own copy of the socketpair end
  ;; now; ours only kept the connection from ever closing.
  (when (fboundp 'bacon-ipc-release-child-fd)
    (bacon-ipc-release-child-fd)))

;;; Programmatic interface

(defun bacon-shell-send (command)
  "Send COMMAND to the Bacon shell from elisp.
Returns (EXIT-CODE . OUTPUT)."
  (bacon-eval command))

(defun bacon-shell-running-p ()
  "Return non-nil if the Bacon shell backend is active."
  (bacon-running-p))

(provide 'cmacs-bacon)
;;; cmacs-bacon.el ends here
