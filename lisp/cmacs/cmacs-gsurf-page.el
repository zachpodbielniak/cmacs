;;; cmacs-gsurf-page.el --- gsurf 0.7: secrets, frames, export, site zoom  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Commands over the libgsurf 0.7 page features (the C half is in
;; cmacs/gsurf/cmacs-gsurf-control.c):
;;
;;   - the secret hold: `cmacs-gsurf-secret-hold-p' and the C gate every
;;     page read passes through (scripts, snapshots, PDF/MHTML export,
;;     frame listings and frame scripts);
;;
;;   - `cmacs-gsurf-fill-secret': type a password from auth-source into
;;     the page, for its current host, after putting the page under a
;;     secret hold.  HUMAN ONLY: it refuses in any agent or RPC context,
;;     and there is deliberately no agent tool, D-Bus method or emacsctl
;;     verb for it;
;;
;;   - frames: `cmacs-gsurf-list-frames', `cmacs-gsurf-eval-in-frame'.
;;     A frame is named by an id from the list or a site (a host), never
;;     by text in its URI;
;;
;;   - `cmacs-gsurf-export': save the page as MHTML, print it to PDF, or
;;     open the print dialog;
;;
;;   - per-site zoom memory behind `cmacs-gsurf-remember-zoom'.
;;
;; Loaded by cmacs-gsurf.el at its end, after cmacs-gsurf-control.el.

;;; Code:

(require 'subr-x)
(require 'cl-lib)
(require 'json)
(require 'url-parse)

;; C primitives (cmacs/gsurf/cmacs-gsurf-control.c, -defuns.c).
(declare-function cmacs-gsurf-secret-hold-p "cmacs-gsurf-control.c" (buffer))
(declare-function cmacs-gsurf-set-secret-hold "cmacs-gsurf-control.c"
                  (buffer))
(declare-function cmacs-gsurf--asked-from-aside-p "cmacs-gsurf-control.c" ())
(declare-function cmacs-gsurf--fill-secret "cmacs-gsurf-control.c"
                  (buffer host selector secret &optional submit callback))
(declare-function cmacs-gsurf-frames "cmacs-gsurf-control.c"
                  (buffer callback))
(declare-function cmacs-gsurf-run-javascript-in-frame "cmacs-gsurf-control.c"
                  (buffer frame script callback &optional require))
(declare-function cmacs-gsurf-click-in-frame "cmacs-gsurf-control.c"
                  (buffer frame x y &optional button modifiers callback))
(declare-function cmacs-gsurf-type-in-frame "cmacs-gsurf-control.c"
                  (buffer frame selector text &optional callback))
(declare-function cmacs-gsurf-export-page "cmacs-gsurf-control.c"
                  (buffer kind &optional file callback))
(declare-function cmacs-gsurf-site-zoom-lookup "cmacs-gsurf-control.c"
                  (file uri))
(declare-function cmacs-gsurf-site-zoom-remember "cmacs-gsurf-control.c"
                  (file uri level default-level))
(declare-function cmacs-gsurf-get-uri "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-known-uri "cmacs-gsurf" (buffer))
(declare-function cmacs-gsurf-set-zoom "cmacs-gsurf-defuns.c" (buffer level))
(declare-function cmacs-gsurf-get-zoom "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-attached-p "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf--target-buffer "cmacs-gsurf-control" ())
(declare-function auth-source-search "auth-source" (&rest spec))

(defvar cmacs-gsurf-default-zoom)
(defvar cmacs-gsurf-load-changed-functions)
(defvar cmacs-gsurf-zoom-changed-functions)
(defvar cmacs-brigade-current-call)
(defvar cmacs-redact--as-model)
(defvar cmacs-redact--in-tool-call)
(defvar cmacs-journal--in-tool-call)


;;;; Secret hold and fill

(defconst cmacs-gsurf-fill-secret-refusal
  "Filling a secret is for the user only"
  "What `cmacs-gsurf-fill-secret' says to an agent or RPC caller.
One fixed sentence: it names no host, entry or page.")

(defun cmacs-gsurf-page--model-facing-p ()
  "Non-nil when this runs for an agent or over an RPC, not for the user.
`inhibit-interaction' is bound by the D-Bus, MCP, bacon and podomation
dispatch; the other three are bound around brigade tool calls and by
`cmacs-redact-as-model'.  A form that comes over an RPC can rebind them
all, so C is asked first: what it answers no form can change."
  (or (cmacs-gsurf--asked-from-aside-p)
      (bound-and-true-p inhibit-interaction)
      (bound-and-true-p cmacs-brigade-current-call)
      (bound-and-true-p cmacs-redact--as-model)
      (bound-and-true-p cmacs-redact--in-tool-call)
      (bound-and-true-p cmacs-journal--in-tool-call)))

(defun cmacs-gsurf-page--refuse-agent ()
  "Signal `user-error' with the fixed refusal in an agent or RPC context."
  (when (cmacs-gsurf-page--model-facing-p)
    (user-error "%s" cmacs-gsurf-fill-secret-refusal)))

(defun cmacs-gsurf-page--host (buffer)
  "Return the lowercased host of gsurf BUFFER's page, or nil."
  (let* ((uri (cmacs-gsurf-known-uri buffer))
         (host (and uri (url-host (url-generic-parse-url uri)))))
    (and host (not (string-empty-p host)) (downcase host))))

(defun cmacs-gsurf-page--entry-label (entry)
  "A label for auth-source ENTRY that never shows its secret."
  (format "%s@%s%s"
          (or (plist-get entry :user) "(no user)")
          (plist-get entry :host)
          (if (plist-get entry :port)
              (format ":%s" (plist-get entry :port))
            "")))

(defun cmacs-gsurf-page--pick-entry (host)
  "Return the auth-source entry for HOST the user picks, or signal.
Only entries that have a secret are offered; with one, it is used."
  (require 'auth-source)
  (let* ((entries (auth-source-search :host host :max 20
                                      :require '(:secret)))
         (labels (mapcar (lambda (e)
                           (cons (cmacs-gsurf-page--entry-label e) e))
                         entries)))
    (cond
     ((null entries)
      (user-error "No auth-source entry with a secret for %s" host))
     ((null (cdr entries)) (car entries))
     (t (cdr (assoc (completing-read
                     (format "Secret for %s: " host) labels nil t)
                    labels))))))

(defun cmacs-gsurf-page--report-fill (host)
  "A callback reporting how filling a secret for HOST went."
  (lambda (result)
    (if (eq result t)
        (message "gsurf: secret for %s typed; the page is under a secret hold"
                 host)
      (message "gsurf: %s" (or (plist-get result :error) "fill failed")))))

;;;###autoload
(defun cmacs-gsurf-fill-secret (&optional selector submit)
  "Type a secret from auth-source into the current gsurf page.

The secret is looked up for the page's current host (one is required;
when several entries match you pick one by user name).  It is typed into
the field that has the focus, or with a prefix argument into the field
matching a CSS SELECTOR you are asked for, and SUBMIT (asked with the
prefix argument) presses Enter afterwards.

The page is put under a secret hold before a key is sent, so no script,
snapshot, export or frame read can see it until the page navigates
away.  The host is checked again at the moment of typing: if the page
moved, nothing is typed.

This is for you only: it refuses, with one fixed message, when an agent,
a tool call or an RPC (D-Bus, MCP, emacsctl) runs it, and no agent tool
exists for it."
  (interactive
   (progn
     (cmacs-gsurf-page--refuse-agent)
     (if current-prefix-arg
         (let ((sel (read-string "Field (CSS selector, empty = focused): ")))
           (list (and (not (string-empty-p sel)) sel)
                 (y-or-n-p "Press Enter afterwards? ")))
       (list nil nil))))
  ;; 1. Never for an agent, whatever reached this function.
  (cmacs-gsurf-page--refuse-agent)
  (require 'cmacs-gsurf-control)
  (let* ((buf (cmacs-gsurf--target-buffer))
         (host (or (cmacs-gsurf-page--host buf)
                   (user-error "This page has no host to look a secret up for")))
         (entry (cmacs-gsurf-page--pick-entry host))
         (secret nil)
         (copy nil))
    ;; 2. The page may have moved while the entry was being picked.
    (unless (equal (cmacs-gsurf-page--host buf) host)
      (user-error "The page left %s; nothing was typed" host))
    ;; 3. The secret lives in a Lisp string only from here to the call,
    ;;    and the copy handed to C is wiped whatever happens.  The C side
    ;;    puts the hold on before typing and re-checks the host.
    (unwind-protect
        (progn
          (setq secret (plist-get entry :secret))
          (when (functionp secret)
            (setq secret (funcall secret)))
          (unless (and (stringp secret) (not (string-empty-p secret)))
            (user-error "The auth-source entry for %s has no secret" host))
          (setq copy (copy-sequence secret))
          (setq secret nil)
          (cmacs-gsurf--fill-secret buf host selector copy submit
                                    (cmacs-gsurf-page--report-fill host)))
      (when (stringp copy)
        (clear-string copy))
      (setq copy nil secret nil))
    host))


;;;; Frames

(defun cmacs-gsurf-page--frames-buffer (source json)
  "Show the frame list JSON of gsurf buffer SOURCE in a buffer."
  (let ((frames (json-parse-string json :object-type 'plist
                                   :false-object nil :null-object nil))
        (out (get-buffer-create "*gsurf-frames*")))
    (with-current-buffer out
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Frames of %s\n\n" (buffer-name source)))
        (insert (format "%-6s %-6s %-7s %-20s %s\n"
                        "ID" "PARENT" "VISIBLE" "BOX" "URI"))
        (seq-doseq (f frames)
          (insert (format "%-6s %-6s %-7s %-20s %s\n"
                          (plist-get f :id)
                          (or (plist-get f :parent) "-")
                          (if (plist-get f :visible) "yes" "no")
                          (format "%dx%d+%d+%d"
                                  (round (or (plist-get f :width) 0))
                                  (round (or (plist-get f :height) 0))
                                  (round (or (plist-get f :x) 0))
                                  (round (or (plist-get f :y) 0)))
                          (or (plist-get f :uri) ""))))
        (goto-char (point-min))
        (special-mode)))
    (display-buffer out)))

;;;###autoload
(defun cmacs-gsurf-list-frames ()
  "List the frames of the current gsurf page in *gsurf-frames*.
Cross-origin frames are included.  Refused while the page holds a
secret (see `cmacs-gsurf-secret-hold-p')."
  (interactive)
  (require 'cmacs-gsurf-control)
  (let ((buf (cmacs-gsurf--target-buffer)))
    (cmacs-gsurf-frames
     buf
     (lambda (result)
       (if (plist-get result :frames)
           (cmacs-gsurf-page--frames-buffer buf (plist-get result :frames))
         (message "gsurf: %s" (plist-get result :error)))))))

;;;###autoload
(defun cmacs-gsurf-eval-in-frame (frame script)
  "Run SCRIPT in FRAME of the current gsurf page and show its value.
FRAME is an id from `cmacs-gsurf-list-frames' or a site (\"host\",
\"host:port\", \"*.host\"); empty is the main frame."
  (interactive (list (read-string "Frame (id or host, empty = main): ")
                     (read-string "JavaScript: ")))
  (require 'cmacs-gsurf-control)
  (cmacs-gsurf-run-javascript-in-frame
   (cmacs-gsurf--target-buffer)
   (and (not (string-empty-p frame)) frame)
   script
   (lambda (result)
     (if (plist-member result :value)
         (message "gsurf frame %s: %s" (plist-get result :frame-id)
                  (plist-get result :value))
       (message "gsurf: %s" (plist-get result :error))))))


;;;; Frame helpers for the agent tools (cmacs-gsurf-tools.el)
;;
;; The tools resolve the buffer (and apply the redaction rules) before
;; they get here; these start the asynchronous frame call and return at
;; once, reporting the outcome in the echo area, as
;; `gsurf_click_element' does.

(defun cmacs-gsurf-page--report (what)
  "A frame-call callback that reports WHAT's outcome in the echo area."
  (lambda (result)
    (unless (or (eq result t) (plist-member result :value))
      (message "gsurf: %s: %s" what (plist-get result :error)))))

(defun cmacs-gsurf-mcp-eval-js-in-frame (script frame buffer)
  "Run SCRIPT in FRAME of gsurf BUFFER (a name), fire-and-forget."
  (cmacs-gsurf-run-javascript-in-frame (get-buffer buffer) frame script
                                       (cmacs-gsurf-page--report "script"))
  "ok")

(defun cmacs-gsurf-mcp-click-in-frame (x y button frame buffer)
  "Click at X, Y inside FRAME of gsurf BUFFER (a name) with BUTTON."
  (cmacs-gsurf-click-in-frame (get-buffer buffer) frame x y button nil
                              (cmacs-gsurf-page--report "click"))
  (format "started: clicking in frame %s (asynchronous; see the echo area)"
          frame))

(defun cmacs-gsurf-mcp-type-in-frame (text selector frame buffer)
  "Type TEXT into SELECTOR's field inside FRAME of gsurf BUFFER (a name)."
  (cmacs-gsurf-type-in-frame (get-buffer buffer) frame selector text
                             (cmacs-gsurf-page--report "typing"))
  (format "started: typing into %s in frame %s (asynchronous; see the \
echo area)" selector frame))


;;;; Export

;;;###autoload
(defun cmacs-gsurf-export (kind &optional file)
  "Save or print the current gsurf page.
KIND is `mhtml' (the page and its resources in one file), `pdf' (print
to FILE, no dialog) or `print' (the print dialog).  FILE is asked for
the first two.  Refused while the page holds a secret."
  (interactive
   (let ((kind (intern (completing-read "Export as: "
                                        '("pdf" "mhtml" "print") nil t))))
     (list kind
           (unless (eq kind 'print)
             (read-file-name (format "Write %s to: " (upcase (symbol-name kind)))
                             nil nil nil
                             (format "page.%s" (if (eq kind 'pdf) "pdf" "mht")))))))
  (require 'cmacs-gsurf-control)
  (let ((path (and file (expand-file-name file))))
    (when (and path (file-exists-p path)
               (called-interactively-p 'interactive)
               (not (y-or-n-p (format "%s exists; replace it? " path))))
      (user-error "Not replaced"))
    (cmacs-gsurf-export-page
     (cmacs-gsurf--target-buffer) kind path
     (lambda (result)
       (if (eq result t)
           (message "gsurf: %s" (if path (format "wrote %s" path) "printed"))
         (message "gsurf: %s" (plist-get result :error)))))
    path))


;;;; Per-site zoom memory

(defcustom cmacs-gsurf-remember-zoom nil
  "Non-nil to remember the zoom level you choose for each site.
The level set with `cmacs-gsurf-zoom-in', `-zoom-out' or `-zoom-reset'
is kept for the page's site (its host) in `cmacs-gsurf-site-zoom-file'
and comes back whenever a page of that site is opened; other sites get
`cmacs-gsurf-default-zoom'.  Zoom set by an agent is not remembered."
  :type 'boolean
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-site-zoom-file
  (expand-file-name "cmacs/gsurf/site-zoom.yaml"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state"))
  "YAML file the per-site zoom levels are kept in.
Read and written by libgsurf (`sites:' mapping host to level), owner
only.  Used only while `cmacs-gsurf-remember-zoom' is non-nil."
  :type 'file
  :group 'cmacs-gsurf)

(defun cmacs-gsurf-page--zoom-file ()
  "Return `cmacs-gsurf-site-zoom-file', its directory created (0700)."
  (let ((dir (file-name-directory
              (expand-file-name cmacs-gsurf-site-zoom-file))))
    (unless (file-directory-p dir)
      (with-file-modes #o700 (make-directory dir t)))
    (expand-file-name cmacs-gsurf-site-zoom-file)))

(defun cmacs-gsurf-page--apply-site-zoom (buffer event)
  "On a committed load of BUFFER, apply its site's remembered zoom.
A load hook (`cmacs-gsurf-load-changed-functions'); EVENT is the load
event.  Does nothing unless `cmacs-gsurf-remember-zoom'."
  (when (and cmacs-gsurf-remember-zoom (eq event 'committed)
             (buffer-live-p buffer))
    (condition-case err
        (let* ((uri (cmacs-gsurf-get-uri buffer))
               (level (and uri (cmacs-gsurf-site-zoom-lookup
                                (cmacs-gsurf-page--zoom-file) uri)))
               (want (or level cmacs-gsurf-default-zoom)))
          (unless (= want (cmacs-gsurf-get-zoom buffer))
            (cmacs-gsurf-set-zoom buffer want)))
      (error (message "gsurf site zoom: %s" (error-message-string err))))))

(defun cmacs-gsurf-page--remember-site-zoom (buffer level)
  "Remember LEVEL for BUFFER's site (`cmacs-gsurf-zoom-changed-functions')."
  (when (and cmacs-gsurf-remember-zoom (buffer-live-p buffer))
    (let ((uri (cmacs-gsurf-known-uri buffer)))
      (when uri
        (condition-case err
            (cmacs-gsurf-site-zoom-remember (cmacs-gsurf-page--zoom-file)
                                            uri level
                                            cmacs-gsurf-default-zoom)
          (error (message "gsurf site zoom: %s"
                          (error-message-string err))))))))

(add-hook 'cmacs-gsurf-load-changed-functions
          #'cmacs-gsurf-page--apply-site-zoom)
(add-hook 'cmacs-gsurf-zoom-changed-functions
          #'cmacs-gsurf-page--remember-site-zoom)


;;;; Sound, reader mode and the page's source

(declare-function cmacs-gsurf-muted-p "cmacs-gsurf-control.c" (buffer))
(declare-function cmacs-gsurf-set-muted "cmacs-gsurf-control.c" (buffer muted))
(declare-function cmacs-gsurf-get-source "cmacs-gsurf-control.c"
                  (buffer callback))
(declare-function cmacs-gsurf-execute-command "cmacs-gsurf-control.c"
                  (buffer command))
(declare-function cmacs-gsurf-site-settings "cmacs-gsurf-control.c" (host))
(declare-function cmacs-gsurf-site-set "cmacs-gsurf-control.c"
                  (pattern key value))
(declare-function cmacs-gsurf-module-set-enabled "cmacs-gsurf-defuns.c"
                  (name enabled))

;;;###autoload
(defun cmacs-gsurf-toggle-mute ()
  "Mute the current gsurf buffer, or let it be heard again."
  (interactive)
  (require 'cmacs-gsurf-control)
  (let ((buffer (cmacs-gsurf--target-buffer)))
    (message "gsurf: %s"
             (if (cmacs-gsurf-set-muted buffer
                                        (not (cmacs-gsurf-muted-p buffer)))
                 "muted" "sound on"))))

;;;###autoload
(defun cmacs-gsurf-reader ()
  "Show the article of the current page alone, or the page again.
Turns gsurf's `reader' module on the first time."
  (interactive)
  (require 'cmacs-gsurf-control)
  (cmacs-gsurf-module-set-enabled "reader" t)
  (cmacs-gsurf-execute-command (cmacs-gsurf--target-buffer) "reader-toggle"))

(defun cmacs-gsurf-page--source-mode (mime)
  "Turn on the major mode for a page of type MIME.
Its hooks do not run: they are for files, and may start a server."
  (delay-mode-hooks
    (pcase (car (split-string (or mime "") ";"))
      ((or "text/html" "application/xhtml+xml") (html-mode))
      ((or "application/json" "application/ld+json") (js-json-mode))
      ((or "text/javascript" "application/javascript") (js-mode))
      ("text/css" (css-mode))
      ((or "text/xml" "application/xml" "application/rss+xml"
           "application/atom+xml")
       (nxml-mode))
      (_ (fundamental-mode)))))

(defun cmacs-gsurf-page--show-source (name uri result)
  "Show RESULT of `cmacs-gsurf-get-source', of URI, in a buffer for NAME."
  (if-let* ((problem (plist-get result :error)))
      (message "gsurf: no source: %s" problem)
    (let ((bytes (plist-get result :source))
          (mime (plist-get result :mime)))
      (with-current-buffer
          (get-buffer-create (format "*gsurf source: %s*" name))
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (decode-coding-string
                   bytes (if (string-match "charset=\\([^; ]+\\)" (or mime ""))
                             (or (locale-charset-to-coding-system
                                  (match-string 1 mime))
                                 'undecided)
                           'undecided)))
          (goto-char (point-min))
          (cmacs-gsurf-page--source-mode mime)
          (setq header-line-format
                (and uri (replace-regexp-in-string "%" "%%" uri)))
          (set-buffer-modified-p nil)
          (view-mode 1))
        (pop-to-buffer (current-buffer))))))

;;;###autoload
(defun cmacs-gsurf-view-source ()
  "Show the source of the current page, as the server sent it.
Refused while the page holds a secret."
  (interactive)
  (require 'cmacs-gsurf-control)
  (let* ((buffer (cmacs-gsurf--target-buffer))
         (uri (cmacs-gsurf-get-uri buffer))
         (name (or (cmacs-gsurf-page--host buffer) "page")))
    (cmacs-gsurf-get-source
     buffer (lambda (result)
              (cmacs-gsurf-page--show-source name uri result)))))


;;;; Settings of one site

(defun cmacs-gsurf-page--read-site-setting (host)
  "Ask for a setting of HOST and its value; return (KEY VALUE)."
  (let* ((rows (cmacs-gsurf-site-settings host))
         (names (mapcar (lambda (r) (plist-get r :key)) rows))
         (row-of (lambda (key)
                   (seq-find (lambda (r) (equal (plist-get r :key) key)) rows)))
         (completion-extra-properties
          (list :annotation-function
                (lambda (key)
                  (let ((r (funcall row-of key)))
                    (format "  %s (%s)  %s"
                            (or (plist-get r :value) "?")
                            (plist-get r :source)
                            (or (plist-get r :description) ""))))))
         (key (completing-read (format "Setting of %s: " host) names nil t))
         (row (funcall row-of key))
         (choices (plist-get row :choices))
         (value (completing-read (format "%s (empty: back to the default): " key)
                                 choices nil (and choices t))))
    (list key (and (not (string-empty-p value)) value))))

;;;###autoload
(defun cmacs-gsurf-site-settings-edit (host key value)
  "Set KEY to VALUE for the site HOST, now and from now on.
Interactively, HOST is the current page's, and the settings are shown
with what they are and why.  VALUE nil goes back to what
`cmacs-gsurf-sites' and the other options say.  Pages of the site are
loaded again when the setting needs it."
  (interactive
   (progn
     (require 'cmacs-gsurf-control)
     (let ((host (or (cmacs-gsurf-page--host (cmacs-gsurf--target-buffer))
                     (user-error "This page is of no site"))))
       (cons host (cmacs-gsurf-page--read-site-setting host)))))
  (cmacs-gsurf-site-set host key value)
  (message "gsurf: %s of %s: %s" key host (or value "the default")))

(provide 'cmacs-gsurf-page)
;;; cmacs-gsurf-page.el ends here
