;;; cmacs-gowl-menu.el --- The gowl session's control surface  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; A gowl session has a compositor and no way to drive the machine
;; around it: no power menu, no network picker, no audio-output
;; chooser.  Omarchy solves this with a Quickshell panel stack plus
;; `omarchy-menu.jsonc' -- a tree of entries with bash guards, rendered
;; by QML.
;;
;; The tree is the good idea.  gowl now keeps one: `menu.yaml', read by
;; src/menu and drawn as a card by modules/menu, with its guards
;; answered inside the compositor rather than forked.  THIS FILE IS THE
;; OTHER FRONT END OVER THAT SAME TREE -- `completing-read' instead of a
;; card -- and that is the half a compositor cannot do: the menu then
;; works in a terminal frame, over `emacsclient -nw' from another
;; machine, and under `emacs --lrg', where nothing the compositor draws
;; is reachable.  It also composes with whatever completion framework is
;; already configured, which no compositor-drawn list ever will.
;;
;; Two front ends, one model, so the two cannot disagree about what the
;; menu contains.  `cmacs-gowl-menu-tree' below is still here and still
;; a defcustom: it is what runs when gowl is not (a --lrg session, a
;; plain GUI Emacs), and anything added to it is added to this front end
;; only.  To add a row to BOTH, put it in ~/.config/gowl/menu.yaml.
;;
;; Bound to Super+Escape by default, through gowl's `custom' keybind
;; action -- so the compositor key runs Elisp instead of spawning a
;; process.  Opening the menu blocks Emacs's main loop while it waits
;; for a choice, but *not* the compositor: under --gowl the compositor
;; runs on its own thread, so the desktop keeps compositing and other
;; clients keep animating with the menu open.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-gowl-switcher)

(defgroup cmacs-gowl-menu nil
  "The gowl session's control surface."
  :group 'cmacs-gowl
  :prefix "cmacs-gowl-menu-")

;;; Running backend commands

(defcustom cmacs-gowl-menu-terminal "gst"
  "Terminal used to host a TUI a menu entry launches."
  :type 'string
  :group 'cmacs-gowl-menu)

(defun cmacs-gowl-menu--run (program &rest args)
  "Run PROGRAM with ARGS asynchronously, discarding output.
Asynchronous because several of these (systemctl, nmcli) can block for
seconds, and the menu should be gone by then."
  (when (executable-find program)
    (make-process :name (concat "cmacs-gowl-menu-" program)
                  :command (cons program args)
                  :noquery t
                  :buffer nil)))

(defun cmacs-gowl-menu--output (program &rest args)
  "Run PROGRAM with ARGS and return its standard output as a string.
Synchronous, so only for the short queries that populate a submenu --
listing wifi networks, audio sinks, bluetooth devices.  Returns nil
when PROGRAM is absent or exits non-zero."
  (when (executable-find program)
    (with-temp-buffer
      (let ((status (apply #'call-process program nil t nil args)))
        (and (eq status 0) (buffer-string))))))

(defun cmacs-gowl-menu--in-terminal (&rest command)
  "Launch COMMAND inside `cmacs-gowl-menu-terminal'.
The escape hatch for anything whose full interface is a TUI: rather
than reimplement nmtui or bluetoothctl badly, offer the real thing."
  (when (fboundp 'cmacs-gowl-spawn-command-or-error)
    (ignore-errors (cmacs-gowl-spawn-command-or-error)))
  (apply #'cmacs-gowl-menu--run cmacs-gowl-menu-terminal "-e" command))

;;; Power

(defcustom cmacs-gowl-menu-confirm-destructive t
  "When non-nil, confirm before reboot, power off and logging out.
These end the session and every unsaved buffer with it, and a menu is
exactly the interface where a mis-click reaches them."
  :type 'boolean
  :group 'cmacs-gowl-menu)

(defun cmacs-gowl-menu--confirm (action)
  "Return non-nil when ACTION should proceed."
  (or (not cmacs-gowl-menu-confirm-destructive)
      (yes-or-no-p (format "%s: are you sure? " action))))

(defun cmacs-gowl-menu-lock ()
  "Lock the session."
  (interactive)
  (if (fboundp 'gowl-lock)
      (gowl-lock)
    (cmacs-gowl-menu--run "loginctl" "lock-session")))

(defun cmacs-gowl-menu-suspend ()
  "Suspend to RAM."
  (interactive)
  (cmacs-gowl-menu--run "systemctl" "suspend"))

(defun cmacs-gowl-menu-hibernate ()
  "Hibernate to disk."
  (interactive)
  (cmacs-gowl-menu--run "systemctl" "hibernate"))

(defun cmacs-gowl-menu-reboot ()
  "Reboot the machine, after confirmation."
  (interactive)
  (when (cmacs-gowl-menu--confirm "Reboot")
    (cmacs-gowl-menu--run "systemctl" "reboot")))

(defun cmacs-gowl-menu-poweroff ()
  "Power the machine off, after confirmation."
  (interactive)
  (when (cmacs-gowl-menu--confirm "Power off")
    (cmacs-gowl-menu--run "systemctl" "poweroff")))

(defun cmacs-gowl-menu-logout ()
  "End the session, after confirmation.
Under `--gowl' the compositor is this Emacs, so this is
`save-buffers-kill-emacs' -- which is the honest thing to call, since
it is what actually happens."
  (interactive)
  (when (cmacs-gowl-menu--confirm "Log out")
    (save-buffers-kill-emacs)))

;;; Audio

(defconst cmacs-gowl-menu--wpctl-tree-chars "[ \t\u2502\u251c\u2514\u2500]*"
  "Leading box-drawing and whitespace in a `wpctl status' line.
wpctl draws its output as a tree, so every node line begins with some
mixture of vertical bars, tees, elbows and dashes before the data.")

(defun cmacs-gowl-menu--wpctl-nodes (kind)
  "Return a list of (LABEL . ID) audio nodes of KIND (\"Sinks\"/\"Sources\").

Parses `wpctl status', which is a drawn tree rather than a table:

  Audio
   ├─ Sinks:
   │      93. USB Audio Analog Stereo       [vol: 1.00]
   │  *   95. Schiit Modi 3E Analog Stereo  [vol: 1.00]

so a line has to be stripped of its box-drawing prefix before anything
can be matched against it, and the leading star marking the default
sits between that prefix and the id.

Both Audio and Video have a `Sources:' section --- microphones in one,
webcams in the other --- so the top-level section is tracked too, and
only Audio's nodes are returned."
  (let ((out (cmacs-gowl-menu--output "wpctl" "status"))
        (top nil) (section nil) (nodes nil))
    (when out
      (dolist (line (split-string out "\n"))
        (cond
         ;; A top-level section is flush left: "Audio", "Video".
         ((string-match "\\`\\([A-Z][A-Za-z]*\\)[ \t]*\\'" line)
          (setq top (match-string 1 line) section nil))
         (t
          (let ((body (replace-regexp-in-string
                       (concat "\\`" cmacs-gowl-menu--wpctl-tree-chars) ""
                       line)))
            (cond
             ((string-match "\\`\\([A-Za-z ]+\\):[ \t]*\\'" body)
              (setq section (match-string 1 body)))
             ((string-match
               "\\`\\(\\*?\\)[ \t]*\\([0-9]+\\)\\. +\\(.*?\\)[ \t]*\\(\\[vol.*\\)?\\'"
               body)
              (when (and (equal top "Audio") (equal section kind))
                (let ((default (equal (match-string 1 body) "*"))
                      (id (match-string 2 body))
                      (name (string-trim (match-string 3 body))))
                  (unless (string-empty-p name)
                    (push (cons (concat (if default "* " "  ") name) id)
                          nodes)))))))))))
    ;; Two of the same headset, or a card with several ports.
    (cmacs-gowl-switcher-unique-labels (nreverse nodes))))

(defun cmacs-gowl-menu-audio-output ()
  "Choose the default audio output."
  (interactive)
  (let ((nodes (cmacs-gowl-menu--wpctl-nodes "Sinks")))
    (unless nodes (user-error "No audio sinks found"))
    (let* ((choice (completing-read "Output: " (mapcar #'car nodes) nil t))
           (id (cdr (assoc choice nodes))))
      (cmacs-gowl-menu--run "wpctl" "set-default" id)
      (message "Default output: %s" (string-trim choice)))))

(defun cmacs-gowl-menu-audio-input ()
  "Choose the default audio input."
  (interactive)
  (let ((nodes (cmacs-gowl-menu--wpctl-nodes "Sources")))
    (unless nodes (user-error "No audio sources found"))
    (let* ((choice (completing-read "Input: " (mapcar #'car nodes) nil t))
           (id (cdr (assoc choice nodes))))
      (cmacs-gowl-menu--run "wpctl" "set-default" id)
      (message "Default input: %s" (string-trim choice)))))

;;; Network

(defun cmacs-gowl-menu--nmcli-rows (fields &rest args)
  "Run nmcli with terse output over FIELDS plus ARGS, returning rows.
Each row is a list of field values.  Terse mode escapes a literal
colon as \\:, so the split has to respect that or an SSID containing a
colon would come back as two fields."
  (let ((out (apply #'cmacs-gowl-menu--output
                    "nmcli" "-t" "-f" fields args)))
    (when out
      (cl-remove-if
       #'null
       (mapcar (lambda (line)
                 (unless (string-empty-p line)
                   (let ((parts nil) (cur "") (i 0) (n (length line)))
                     (while (< i n)
                       (let ((ch (aref line i)))
                         (cond
                          ((and (eq ch ?\\) (< (1+ i) n))
                           (setq cur (concat cur (string (aref line (1+ i)))))
                           (setq i (1+ i)))
                          ((eq ch ?:) (push cur parts) (setq cur ""))
                          (t (setq cur (concat cur (string ch))))))
                       (setq i (1+ i)))
                     (push cur parts)
                     (nreverse parts))))
               (split-string out "\n"))))))

(defun cmacs-gowl-menu-wifi-connect ()
  "Pick a visible wifi network and connect to it.
Networks needing a password that NetworkManager does not already hold
are handed to nmtui, which knows how to ask."
  (interactive)
  (let* ((rows (cmacs-gowl-menu--nmcli-rows
                "IN-USE,SSID,SIGNAL,SECURITY" "device" "wifi" "list"))
         (entries (cl-remove-if
                   (lambda (r) (string-empty-p (or (nth 1 r) "")))
                   rows)))
    (unless entries (user-error "No wifi networks visible"))
    (let* ((labels (mapcar (lambda (r)
                             (format "%s %-28s %3s%%  %s"
                                     (if (equal (nth 0 r) "*") "*" " ")
                                     (nth 1 r) (or (nth 2 r) "?")
                                     (or (nth 3 r) "")))
                           entries))
           (choice (completing-read "Wifi: " labels nil t))
           (ssid (nth 1 (nth (cl-position choice labels :test #'equal)
                             entries))))
      (message "Connecting to %s..." ssid)
      (let ((proc (cmacs-gowl-menu--run "nmcli" "device" "wifi"
                                        "connect" ssid)))
        (when proc
          (set-process-sentinel
           proc
           (lambda (p _e)
             (when (memq (process-status p) '(exit signal))
               (if (zerop (process-exit-status p))
                   (message "Connected to %s" ssid)
                 ;; The usual cause is a password NetworkManager does
                 ;; not have.  nmtui can ask for one; this cannot.
                 (message "Could not connect to %s -- opening nmtui" ssid)
                 (cmacs-gowl-menu--in-terminal "nmtui-connect"))))))))))

(defun cmacs-gowl-menu-network-toggle-wifi ()
  "Toggle the wifi radio."
  (interactive)
  (let* ((state (string-trim (or (cmacs-gowl-menu--output
                                  "nmcli" "radio" "wifi") "")))
         (on (equal state "enabled")))
    (cmacs-gowl-menu--run "nmcli" "radio" "wifi" (if on "off" "on"))
    (message "Wifi %s" (if on "off" "on"))))

(defun cmacs-gowl-menu-network-status ()
  "Show NetworkManager device status."
  (interactive)
  (let ((out (cmacs-gowl-menu--output "nmcli" "device" "status")))
    (if out
        (with-current-buffer (get-buffer-create "*network status*")
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert out))
          (goto-char (point-min))
          (special-mode)
          (display-buffer (current-buffer)))
      (user-error "nmcli returned nothing"))))

;;; Bluetooth

(defun cmacs-gowl-menu--bt-devices ()
  "Return a list of (LABEL . MAC) known bluetooth devices."
  (let ((out (cmacs-gowl-menu--output "bluetoothctl" "devices")))
    (when out
      (cl-remove-if
       #'null
       (mapcar (lambda (line)
                 (when (string-match "^Device \\([0-9A-F:]+\\) \\(.*\\)$" line)
                   (cons (format "%-24s %s" (match-string 2 line)
                                 (match-string 1 line))
                         (match-string 1 line))))
               (split-string out "\n"))))))

(defun cmacs-gowl-menu-bluetooth-connect ()
  "Connect to a known bluetooth device."
  (interactive)
  (let ((devices (cmacs-gowl-menu--bt-devices)))
    (unless devices (user-error "No known bluetooth devices"))
    (let* ((choice (completing-read "Connect: " (mapcar #'car devices) nil t))
           (mac (cdr (assoc choice devices))))
      (message "Connecting to %s..." (string-trim choice))
      (cmacs-gowl-menu--run "bluetoothctl" "connect" mac))))

(defun cmacs-gowl-menu-bluetooth-disconnect ()
  "Disconnect a bluetooth device."
  (interactive)
  (let ((devices (cmacs-gowl-menu--bt-devices)))
    (unless devices (user-error "No known bluetooth devices"))
    (let* ((choice (completing-read "Disconnect: " (mapcar #'car devices) nil t))
           (mac (cdr (assoc choice devices))))
      (cmacs-gowl-menu--run "bluetoothctl" "disconnect" mac))))

(defun cmacs-gowl-menu-bluetooth-toggle ()
  "Toggle the bluetooth radio."
  (interactive)
  (let* ((out (or (cmacs-gowl-menu--output "bluetoothctl" "show") ""))
         (on (string-match-p "Powered: yes" out)))
    (cmacs-gowl-menu--run "bluetoothctl" "power" (if on "off" "on"))
    (message "Bluetooth %s" (if on "off" "on"))))

;;; The tree

(defcustom cmacs-gowl-menu-tree
  '(("Applications"
     :items (("Launcher"      :call cmacs-gowl-menu--launcher)
             ("Run command"   :call cmacs-gowl-menu--runner)
             ("Terminal"      :call cmacs-gowl-menu--terminal)))
    ("Audio"
     :when (executable-find "wpctl")
     :items (("Output device"  :call cmacs-gowl-menu-audio-output)
             ("Input device"   :call cmacs-gowl-menu-audio-input)
             ("Volume up"      :call cmacs-gowl-volume-raise)
             ("Volume down"    :call cmacs-gowl-volume-lower)
             ("Mute output"    :call cmacs-gowl-volume-mute-toggle)
             ("Mute microphone" :call cmacs-gowl-mic-mute-toggle)))
    ("Network"
     :when (executable-find "nmcli")
     :items (("Wifi networks"  :call cmacs-gowl-menu-wifi-connect)
             ("Toggle wifi"    :call cmacs-gowl-menu-network-toggle-wifi)
             ("Status"         :call cmacs-gowl-menu-network-status)
             ("Editor (nmtui)" :call cmacs-gowl-menu--nmtui)))
    ("Bluetooth"
     :when (executable-find "bluetoothctl")
     :items (("Connect"        :call cmacs-gowl-menu-bluetooth-connect)
             ("Disconnect"     :call cmacs-gowl-menu-bluetooth-disconnect)
             ("Toggle radio"   :call cmacs-gowl-menu-bluetooth-toggle)))
    ("Display"
     :items (("Brightness up"   :call cmacs-gowl-brightness-up)
             ("Brightness down" :call cmacs-gowl-brightness-down)
             ("Monitors"        :call cmacs-gowl-menu--monitors)))
    ("Compositor"
     :when (and (fboundp 'gowl-running-p) (gowl-running-p))
     :items (("Keybind cheatsheet" :call cmacs-gowl-describe-keybinds)
             ("Reload config"      :call cmacs-gowl-reload-config)
             ("Layout"             :call cmacs-gowl-menu-layout)
             ("System tray"        :call cmacs-tray
              :when (fboundp 'cmacs-tray))
             ("Palette"            :call cmacs-gowl-set-palette
              :when (fboundp 'cmacs-gowl-set-palette))
             ("Palette from theme" :call cmacs-gowl-palette-apply
              :when (fboundp 'cmacs-gowl-palette-apply))
             ("Next layout"        :call (lambda () (gowl-cycle-layout)))))
    ("Power"
     :items (("Lock"      :call cmacs-gowl-menu-lock)
             ("Suspend"   :call cmacs-gowl-menu-suspend)
             ("Hibernate" :call cmacs-gowl-menu-hibernate
              :when (cmacs-gowl-menu--can-hibernate-p))
             ("Log out"   :call cmacs-gowl-menu-logout)
             ("Reboot"    :call cmacs-gowl-menu-reboot)
             ("Power off" :call cmacs-gowl-menu-poweroff))))
  "The control-surface menu, as data.

A list of (LABEL . PLIST).  A group carries `:items', itself a list of
the same shape, so groups nest to any depth.  A leaf carries `:call',
either a command symbol or a function.

`:when' is an Elisp form evaluated when the menu is built; an entry
whose form returns nil is not shown.  That is how a machine without
bluetooth simply has no Bluetooth group rather than a group whose every
item errors.  Guards run in-process --- Omarchy forks a bash process
per menu open to evaluate the equivalent.

Add to this from `init.el' like any other defcustom; nothing here is
privileged over what you add."
  :type 'sexp
  :group 'cmacs-gowl-menu)

(defun cmacs-gowl-menu--can-hibernate-p ()
  "Return non-nil when the system claims it can hibernate.
Offering an entry that answers \"Not enough swap space\" is worse than
not offering it."
  (let ((out (cmacs-gowl-menu--output "systemctl" "hibernate" "--dry-run")))
    (and out t)))

(declare-function gowl-spawn "cmacs-gowl.c" (command))

(defun cmacs-gowl-menu--run-command (command)
  "Launch COMMAND, a command line: from gowl when it runs, else from here."
  (if (and (fboundp 'gowl-running-p) (gowl-running-p))
      (gowl-spawn command)
    (let ((proc (start-process-shell-command
                 "cmacs-gowl-menu-command" nil command)))
      (set-process-query-on-exit-flag proc nil)
      proc)))

(defun cmacs-gowl-menu--launcher ()
  "Run the configured application launcher."
  (interactive)
  (if (bound-and-true-p cmacs-gowl-menu-command)
      (cmacs-gowl-menu--run-command cmacs-gowl-menu-command)
    (cmacs-gowl-menu--run "wofi" "--show" "drun")))

(defun cmacs-gowl-menu--runner ()
  "Run the configured run-command dialog."
  (interactive)
  (if (bound-and-true-p cmacs-gowl-run-command)
      (cmacs-gowl-menu--run-command cmacs-gowl-run-command)
    (cmacs-gowl-menu--run "wofi" "--show" "run")))

(defun cmacs-gowl-menu--terminal ()
  "Launch a terminal."
  (interactive)
  (cmacs-gowl-menu--run cmacs-gowl-menu-terminal))

(defun cmacs-gowl-menu--nmtui ()
  "Open nmtui in a terminal."
  (interactive)
  (cmacs-gowl-menu--in-terminal "nmtui"))

(defun cmacs-gowl-menu-layout ()
  "Choose a compositor layout.

Offers whatever is registered rather than a hardcoded three, so a
layout module that is loaded appears here by name --- and so the list
cannot drift from what the compositor will actually accept, which is
how a `Float layout' entry that silently did tile survived."
  (interactive)
  (unless (fboundp 'gowl-list-layouts)
    (user-error "Gowl is not available"))
  (let ((layouts (ignore-errors (gowl-list-layouts))))
    (unless layouts (user-error "No layouts registered (is gowl running?)"))
    (let ((choice (completing-read
                   (format "Layout (now %s): "
                           (or (ignore-errors (gowl-get-layout)) "?"))
                   layouts nil t)))
      (if (gowl-set-layout choice)
          (message "Layout: %s" choice)
        (user-error "Compositor refused layout %s" choice)))))

(defun cmacs-gowl-menu--monitors ()
  "Show the compositor's monitor list."
  (interactive)
  (unless (fboundp 'gowl-list-monitors)
    (user-error "Gowl is not available"))
  (with-current-buffer (get-buffer-create "*gowl monitors*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (dolist (m (gowl-list-monitors))
        (insert (format "%S\n\n" m))))
    (goto-char (point-min))
    (special-mode)
    (display-buffer (current-buffer))))

;;; The compositor's tree

(declare-function gowl-menu-available-p "cmacs-gowl" ())
(declare-function gowl-menu-items "cmacs-gowl" (&optional route search))
(declare-function gowl-menu-activate "cmacs-gowl" (route))
(declare-function gowl-menu-title "cmacs-gowl" (&optional route))
(declare-function gowl-menu-parent "cmacs-gowl" (route))
(declare-function gowl-menu-reload "cmacs-gowl" ())
(declare-function gowl-menu-source "cmacs-gowl" ())

(defcustom cmacs-gowl-menu-prefer-compositor t
  "When non-nil, `cmacs-gowl-menu' shows the compositor's menu tree.

That is the tree in `menu.yaml' -- the same rows the on-screen card
shows on Super+Space, with the same guards and the same actions, so the
two surfaces agree about what the session can do.

Set this to nil to use `cmacs-gowl-menu-tree' even under gowl.  Either
way the Elisp tree is what runs when gowl is not: a `--lrg' session or a
plain GUI Emacs has no compositor to ask."
  :type 'boolean
  :group 'cmacs-gowl-menu)

(defun cmacs-gowl-menu--compositor-p ()
  "Return non-nil when the compositor has a menu tree to show."
  (and cmacs-gowl-menu-prefer-compositor
       (fboundp 'gowl-menu-available-p)
       (ignore-errors (gowl-menu-available-p))))

(defun cmacs-gowl-menu--annotate (row)
  "Return the completion string for ROW, a plist from `gowl-menu-items'."
  (let ((label (or (plist-get row :label) "?")))
    (concat label
            ;; The same two marks the card draws, for the same reasons:
            ;; a tick says "this is what it is set to" and the chevron
            ;; says pressing this opens another list rather than doing
            ;; something.
            (cond ((plist-get row :checked) " ✓")
                  ((plist-get row :submenu) " ›")
                  (t "")))))

(defun cmacs-gowl-menu--read (route)
  "Present the compositor's rows under ROUTE and act on the choice.
Recurses into a submenu, so backing out of one level is
\[keyboard-quit] and starting again --- which is what
`completing-read' gives and a card has to implement."
  (let* ((rows (cl-remove-if (lambda (r) (plist-get r :disabled))
                             (gowl-menu-items route)))
         (title (gowl-menu-title route)))
    (unless rows
      (user-error "Nothing available in %s" title))
    (let* ((choices (mapcar (lambda (r)
                              (cons (cmacs-gowl-menu--annotate r) r))
                            rows))
           (picked (completing-read (concat title ": ")
                                    (mapcar #'car choices) nil t))
           (row (cdr (assoc picked choices)))
           (result (and row (gowl-menu-activate (plist-get row :route)))))
      (cond
       ;; A route back: the compositor opened a submenu and told us
       ;; which one, rather than us deriving it from the row.
       ((stringp result) (cmacs-gowl-menu--read result))
       ;; `stay' is a row meant to be pressed again -- volume, a step
       ;; through the backdrops -- so offer the same list once more.
       ((eq result 'stay) (cmacs-gowl-menu--read route))
       ((eq result 'ran) nil)
       (t (user-error "Menu entry %s does nothing"
                      (or (plist-get row :label) "?")))))))

;;;###autoload
(defun cmacs-gowl-menu-search (query)
  "Search the compositor's whole menu tree for QUERY and run a match.

The same global search the card does when you type into it: the word
you know finds the row without your knowing which submenu it is in."
  (interactive "sMenu search: ")
  (unless (cmacs-gowl-menu--compositor-p)
    (user-error "The compositor has no menu tree"))
  (let* ((rows (cl-remove-if (lambda (r) (plist-get r :disabled))
                             (gowl-menu-items nil query))))
    (unless rows
      (user-error "Nothing matches %s" query))
    (let* ((choices (mapcar (lambda (r)
                              (cons (concat (cmacs-gowl-menu--annotate r)
                                            (let ((d (plist-get r :detail)))
                                              (if d (format "  (%s)" d) "")))
                                    r))
                            rows))
           (picked (completing-read (format "Menu (%s): " query)
                                    (mapcar #'car choices) nil t))
           (row (cdr (assoc picked choices)))
           (result (and row (gowl-menu-activate (plist-get row :route)))))
      (when (stringp result)
        (cmacs-gowl-menu--read result)))))

;;;###autoload
(defun cmacs-gowl-menu-on-screen (&optional route)
  "Open the compositor's own menu card, at ROUTE.

The card is modules/menu drawing on the compositor: it appears over
every window rather than inside a frame, which is what you want when
the thing you are about to change is a window.  Interactively with a
prefix argument, prompt for the route."
  (interactive
   (list (when current-prefix-arg
           (read-string "Route: " nil nil "root"))))
  (unless (fboundp 'gowl-run-command)
    (user-error "Gowl is not available"))
  (gowl-run-command (if route (format "menu-open %s" route) "menu")))

;;;###autoload
(defun cmacs-gowl-menu-reload ()
  "Re-read the compositor's menu.yaml, and say what it read."
  (interactive)
  (unless (fboundp 'gowl-menu-reload)
    (user-error "Gowl is not available"))
  (let ((n (gowl-menu-reload)))
    (message "Menu: %d entries from %s" n
             (or (gowl-menu-source) "nowhere"))))

;;; Rendering

(defun cmacs-gowl-menu--visible-p (entry)
  "Return non-nil when ENTRY's `:when' guard passes.
A guard that signals is treated as a failed guard rather than being
allowed to abort the whole menu: one broken entry should cost itself,
not the control surface."
  ;; plist-member, not plist-get: an entry written `:when nil' to
  ;; disable it must stay hidden, and plist-get cannot tell that from
  ;; an entry with no :when at all.
  (let ((cell (plist-member (cdr entry) :when)))
    (or (null cell)
        (condition-case err
            (and (eval (cadr cell) t) t)
          (error
           (message "cmacs-gowl-menu: guard for %S failed: %s"
                    (car entry) (error-message-string err))
           nil)))))

(defun cmacs-gowl-menu--level (entries breadcrumb)
  "Present ENTRIES, a menu level, under BREADCRUMB."
  (let* ((visible (cl-remove-if-not #'cmacs-gowl-menu--visible-p entries))
         (labels (mapcar (lambda (e)
                           (if (plist-get (cdr e) :items)
                               (concat (car e) " >")
                             (car e)))
                         visible)))
    (unless visible
      (user-error "Nothing available in %s" breadcrumb))
    (let* ((choice (completing-read (concat breadcrumb ": ") labels nil t))
           (idx (cl-position choice labels :test #'equal))
           (entry (nth idx visible))
           (items (plist-get (cdr entry) :items))
           (call (plist-get (cdr entry) :call)))
      (cond
       (items (cmacs-gowl-menu--level
               items (concat breadcrumb " / " (car entry))))
       ;; A plain function is as good as a command here.
       ((commandp call) (call-interactively call))
       ((functionp call) (funcall call))
       (call (eval call t))
       (t (user-error "Menu entry %S does nothing" (car entry)))))))

;;;###autoload
(defun cmacs-gowl-menu ()
  "Open the gowl control surface.

A tree of power, audio, network, bluetooth, display and compositor
actions, rendered with `completing-read' so it works in a GUI frame, a
terminal, over `emacsclient -nw', and under `emacs --lrg' alike.

Under gowl the entries are the COMPOSITOR\='s: the same `menu.yaml' the
on-screen card shows, so this and Super+Space are two views of one
thing.  Without gowl -- or with `cmacs-gowl-menu-prefer-compositor'
nil -- they come from `cmacs-gowl-menu-tree', which is a defcustom:
adding one is a line in `init.el'.

`cmacs-gowl-menu-on-screen' opens the card instead, and
`cmacs-gowl-menu-search' searches the whole tree at once."
  (interactive)
  (if (cmacs-gowl-menu--compositor-p)
      (cmacs-gowl-menu--read nil)
    (cmacs-gowl-menu--level cmacs-gowl-menu-tree "Menu")))

(provide 'cmacs-gowl-menu)

;;; cmacs-gowl-menu.el ends here
