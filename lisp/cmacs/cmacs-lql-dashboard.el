;;; cmacs-lql-dashboard.el --- Org files with live charts in them  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; Author: Zach Podbielniak
;; Keywords: data, tools
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;; CMacs is free software: you can redistribute it and/or modify it
;; under the terms of the GNU Affero General Public License as published
;; by the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; CMacs is distributed in the hope that it will be useful, but WITHOUT
;; ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
;; FITNESS FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public
;; License for more details.

;; You should have received a copy of the GNU Affero General Public
;; License along with CMacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; In an Org file, with `cmacs-lql-dashboard-mode' on,
;;
;;   #+begin_lql :live 5m :height 12 :title "Where the time went"
;;   fetch activity | filter time > now() - 1d
;;   | summarize minutes = sum(duration) / 1m, by: app
;;   | sort minutes DESC | limit 8 | chart hbar, x: app, y: minutes
;;   #+end_lql
;;
;; draws its chart under itself and draws it again every five minutes.
;; A `#+begin_src lql :live 5m' block is a panel too; without :live it is
;; Babel's and is left alone.
;;
;; What is drawn is an overlay.  The file is never written: not its text,
;; not its modified flag.  `cmacs-lql-dashboard-snapshot' is how a
;; drawing gets into the file, and only when you run it.
;;
;; A panel runs while a window shows the buffer, and not otherwise, one
;; at a time, and waits for whoever else is using the engine.
;;
;; LQL can run programs (exec) and read any file, so opening somebody's
;; Org file must not run what is in it.  A dashboard runs nothing until
;; you have read its queries and said yes, and the yes is remembered for
;; exactly those queries in exactly that file: change one and you are
;; asked again.  An agent cannot say yes.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-lql)
(require 'cmacs-lql-chart)

(declare-function cmacs-redact-active-p "cmacs-redact" ())
(defvar cmacs-journal--in-tool-call)
(defvar cmacs-lql-dashboard-mode)

(defgroup cmacs-lql-dashboard nil
  "Org files with live LQL charts in them."
  :group 'cmacs-lql
  :prefix "cmacs-lql-dashboard-")

(defcustom cmacs-lql-dashboard-trust-file
  (expand-file-name "cmacs/lql-dashboards"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state"))
  "Where it is remembered which dashboards you let run.
One line each: a hash of the file's name and its queries."
  :type 'file)

(defcustom cmacs-lql-dashboard-min-interval 5
  "Least number of seconds between two runs of a panel."
  :type 'natnum)

(defcustom cmacs-lql-dashboard-width 90
  "Most columns a panel is drawn wide."
  :type 'natnum)

(defface cmacs-lql-dashboard-note '((t :inherit shadow))
  "Face of what a panel says under its drawing.")

(cl-defstruct (cmacs-lql-dashboard-panel (:constructor cmacs-lql-dashboard--panel-make)
                                         (:copier nil))
  query every height title kind overlay
  due running request chart table error elapsed ran)

(defvar-local cmacs-lql-dashboard--panels nil "This buffer's panels.")
(defvar-local cmacs-lql-dashboard--timer nil "The one timer behind them.")
(defvar-local cmacs-lql-dashboard--trusted nil
  "The hash of the queries this buffer may run, or nil.")

;;;; Finding panels

(defconst cmacs-lql-dashboard--block
  "^[ \t]*#\\+begin_\\(lql\\|src[ \t]+lql\\)\\_>\\(.*\\)$"
  "Regexp matching the first line of a panel's block.")

(defconst cmacs-lql-dashboard--max-query 8000
  "Most characters a panel's query may have.
Where its end is looked for, so that a block somebody is still writing
does not have the rest of a large file searched on every tick.")

(defun cmacs-lql-dashboard--seconds (s)
  "S, an interval like 30s, 5m or 1h, in seconds; nil when it is not one."
  (and (stringp s)
       (string-match "\\`\\([0-9]+\\)\\([smh]?\\)\\'" s)
       (max cmacs-lql-dashboard-min-interval
            (* (string-to-number (match-string 1 s))
               (pcase (match-string 2 s) ("m" 60) ("h" 3600) (_ 1))))))

(defun cmacs-lql-dashboard--args (line)
  "The :KEY VALUE pairs of a block's LINE, as a plist of strings."
  (let ((pos 0) out)
    (while (string-match "\\(:[a-z-]+\\)\\(?:[ \t]+\\(\"\\(?:[^\"]*\\)\"\\|[^ \t:\"][^ \t]*\\)\\)?"
                         line pos)
      (setq pos (match-end 0))
      (setq out (plist-put out (intern (match-string 1 line))
                           (if (match-string 2 line)
                               (string-trim (match-string 2 line) "\"" "\"")
                             t))))
    out))

(defun cmacs-lql-dashboard-scan ()
  "The panels written in this buffer: a list of (BEG END PLIST).
PLIST has :query :every :height :title and :kind.  Reads, runs nothing."
  (let (out)
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (let ((case-fold-search t))
          (while (re-search-forward cmacs-lql-dashboard--block nil t)
            (let* ((src (string-prefix-p "src" (downcase (match-string 1))))
                   (beg (match-beginning 0))
                   (line (match-string-no-properties 2))
                   (from (min (point-max) (1+ (match-end 0))))
                   (found (re-search-forward
                           "^[ \t]*#\\+end_\\(?:lql\\|src\\)[ \t]*$"
                           (min (point-max) (+ from cmacs-lql-dashboard--max-query)) t))
                   (end (or found from))
                   (query (if found
                              (string-trim (buffer-substring-no-properties
                                            from (max from (match-beginning 0))))
                            ""))
                   (args (cmacs-lql-dashboard--args line))
                   (live (plist-get args :live))
                   (every (cmacs-lql-dashboard--seconds live)))
              (when (and (not (string-empty-p query)) (or every (not src)))
                (push (list beg end
                            (list :query query
                                  :every every
                                  :height (max 4 (min 60 (string-to-number
                                                          (format "%s" (or (plist-get args :height) 14)))))
                                  :title (plist-get args :title)
                                  :kind (plist-get args :kind)))
                      out)))))))
    (nreverse out)))

;;;; Trust

;; A file cannot say of itself that it was read.
(put 'cmacs-lql-dashboard--trusted 'risky-local-variable t)
(put 'cmacs-lql-dashboard--panels 'risky-local-variable t)
(put 'cmacs-lql-dashboard-trust-file 'risky-local-variable t)
(put 'cmacs-lql-dashboard-auto 'risky-local-variable t)

(defun cmacs-lql-dashboard--hash ()
  "What identifies this buffer's queries, in this file."
  (secure-hash 'sha256
               (concat (if buffer-file-name (file-truename buffer-file-name) "")
                       "\0"
                       (mapconcat (lambda (p) (plist-get (nth 2 p) :query))
                                  (cmacs-lql-dashboard-scan) "\0"))))

(defun cmacs-lql-dashboard--remembered-p (hash)
  "Non-nil when HASH was let run before."
  (and buffer-file-name
       (file-readable-p cmacs-lql-dashboard-trust-file)
       (with-temp-buffer
         (insert-file-contents cmacs-lql-dashboard-trust-file)
         (re-search-forward (concat "^" (regexp-quote hash) "$") nil t))))

(defun cmacs-lql-dashboard--remember (hash)
  "Remember that HASH may run."
  (when (and buffer-file-name (not (cmacs-lql-dashboard--remembered-p hash)))
    (make-directory (file-name-directory cmacs-lql-dashboard-trust-file) t)
    (with-file-modes #o600
      (write-region (concat hash "\n") nil cmacs-lql-dashboard-trust-file t 'quiet))))

(defun cmacs-lql-dashboard-forget ()
  "Forget every dashboard you let run.  Each asks again."
  (interactive)
  (when (file-exists-p cmacs-lql-dashboard-trust-file)
    (delete-file cmacs-lql-dashboard-trust-file t))
  (message "Every dashboard will ask again"))

(defun cmacs-lql-dashboard--agent-p ()
  "Non-nil when this runs for a model rather than for the user."
  (or inhibit-interaction
      (bound-and-true-p cmacs-journal--in-tool-call)
      (and (require 'cmacs-redact nil t) (cmacs-redact-active-p))))

(defun cmacs-lql-dashboard--ask (panels)
  "Show PANELS' queries and ask whether they may run."
  (save-window-excursion
    (with-current-buffer (get-buffer-create "*LQL dashboard*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "This file would run:\n\n")
        (dolist (p panels)
          (insert (if (plist-get (nth 2 p) :every)
                      (format "every %d s:\n" (plist-get (nth 2 p) :every))
                    "once:\n")
                  (replace-regexp-in-string "^" "    " (plist-get (nth 2 p) :query))
                  "\n\n"))
        (goto-char (point-min)))
      (special-mode)
      (pop-to-buffer (current-buffer)))
    (unwind-protect
        (yes-or-no-p (format "Run these %d queries, now and when this file is opened again? "
                             (length panels)))
      (when (get-buffer "*LQL dashboard*") (kill-buffer "*LQL dashboard*")))))

(defun cmacs-lql-dashboard--may-run-p (panels)
  "Non-nil when this buffer's PANELS may run; ask when it is not known."
  (let ((hash (cmacs-lql-dashboard--hash)))
    (cond ((equal hash cmacs-lql-dashboard--trusted) t)
          ((cmacs-lql-dashboard--remembered-p hash)
           (setq cmacs-lql-dashboard--trusted hash))
          ((or noninteractive (cmacs-lql-dashboard--agent-p)) nil)
          ((cmacs-lql-dashboard--ask panels)
           (cmacs-lql-dashboard--remember hash)
           (setq cmacs-lql-dashboard--trusted hash)))))

;;;; Drawing

(defun cmacs-lql-dashboard--columns ()
  "How many columns wide a panel is drawn."
  (let ((w (get-buffer-window (current-buffer) t)))
    (max 30 (min cmacs-lql-dashboard-width
                 (if w (- (window-body-width w) 4) cmacs-lql-dashboard-width)))))

(defun cmacs-lql-dashboard--table-text (table height)
  "TABLE as text, HEIGHT rows of it."
  (let* ((cols (plist-get table :columns))
         (rows (seq-take (plist-get table :rows) height))
         (cell (lambda (v) (cond ((null v) "") ((stringp v) (replace-regexp-in-string "\n" " " v))
                                 ((eq v :false) "false") ((eq v t) "true")
                                 ((floatp v) (format "%.6g" v))
                                 (t (format "%s" v)))))
         (widths (cl-loop for c in cols for i from 0
                          collect (min 40 (apply #'max (string-width (car c))
                                                 (mapcar (lambda (r) (string-width
                                                                      (funcall cell (aref r i))))
                                                         rows)))))
         (line (lambda (cells)
                 (string-trim-right
                  (string-join (cl-mapcar (lambda (c w)
                                            (string-pad (truncate-string-to-width c w nil nil "…") w))
                                          cells widths)
                               "  ")))))
    (concat (propertize (funcall line (mapcar #'car cols)) 'face 'bold) "\n"
            (mapconcat (lambda (r) (funcall line (mapcar cell (append r nil)))) rows "\n")
            "\n")))

(defun cmacs-lql-dashboard--indent (text)
  "TEXT, two columns in."
  (replace-regexp-in-string "^" "  " (string-trim-right text "\n")))

(defun cmacs-lql-dashboard--picture (panel)
  "What PANEL shows, as a string."
  (let ((chart (cmacs-lql-dashboard-panel-chart panel))
        (table (cmacs-lql-dashboard-panel-table panel))
        (height (cmacs-lql-dashboard-panel-height panel)))
    (cond
     ((cmacs-lql-dashboard-panel-error panel)
      (propertize (concat "  " (cmacs-lql-dashboard-panel-error panel)) 'face 'error))
     (chart
      (condition-case err
          (let ((w (get-buffer-window (current-buffer) t)))
            (with-selected-frame (if w (window-frame w) (selected-frame))
              (if (cmacs-lql-chart-svg-p)
                  (concat "  " (propertize
                                " " 'display
                                (cmacs-lql-chart-image
                                 chart
                                 (* (cmacs-lql-dashboard--columns) (frame-char-width))
                                 (* height (frame-char-height)))))
                (cmacs-lql-dashboard--indent
                 (cmacs-lql-chart-text chart (cmacs-lql-dashboard--columns) height)))))
        (cmacs-lql-error (propertize (concat "  " (cadr err)) 'face 'error))))
     (table (cmacs-lql-dashboard--indent
             (cmacs-lql-dashboard--table-text table height)))
     (t (propertize "  waiting…" 'face 'cmacs-lql-dashboard-note)))))

(defun cmacs-lql-dashboard--show (panel)
  "Draw PANEL under its block."
  (let ((ov (cmacs-lql-dashboard-panel-overlay panel)))
    (when (overlay-buffer ov)
      (with-current-buffer (overlay-buffer ov)
        (overlay-put
         ov 'after-string
         ;; The newline before carries no face of the block's end line.
         (concat (propertize "\n" 'face 'default)
                 (if (cmacs-lql-dashboard-panel-title panel)
                     (propertize (format "  %s\n" (cmacs-lql-dashboard-panel-title panel))
                                 'face 'bold)
                   "")
                 (cmacs-lql-dashboard--picture panel)
                 "\n"
                 (propertize
                  (format "  %s%s%s"
                          (if (cmacs-lql-dashboard-panel-ran panel)
                              (format-time-string "%H:%M:%S"
                                                  (cmacs-lql-dashboard-panel-ran panel))
                            "")
                          (if (cmacs-lql-dashboard-panel-elapsed panel)
                              (format ", %.2fs" (cmacs-lql-dashboard-panel-elapsed panel))
                            "")
                          (if (cmacs-lql-dashboard-panel-every panel)
                              (format ", every %ds" (cmacs-lql-dashboard-panel-every panel))
                            ""))
                  'face 'cmacs-lql-dashboard-note)))))))

;;;; Running

(defun cmacs-lql-dashboard--run (panel)
  "Run PANEL's query, and draw it when the answer comes."
  (let ((buffer (current-buffer))
        (kind (cmacs-lql-dashboard-panel-kind panel)))
    (setf (cmacs-lql-dashboard-panel-running panel) t
          (cmacs-lql-dashboard-panel-due panel)
          (and (cmacs-lql-dashboard-panel-every panel)
               (+ (float-time) (cmacs-lql-dashboard-panel-every panel))))
    (condition-case err
        (setf (cmacs-lql-dashboard-panel-request panel)
              (cmacs-lql-run
               (cmacs-lql-dashboard-panel-query panel)
               (lambda (payload)
                 (setf (cmacs-lql-dashboard-panel-running panel) nil)
                 (if (and (buffer-live-p buffer)
                          (buffer-local-value 'cmacs-lql-dashboard-mode buffer)
                          (memq panel (buffer-local-value
                                       'cmacs-lql-dashboard--panels buffer)))
                     (with-current-buffer buffer
                       (unwind-protect
                           (cmacs-lql-dashboard--take panel payload kind)
                         (cmacs-lql-dashboard--arm)))
                   ;; Nobody wants it any more: its rows go back.
                   (when-let* (((eq :ok (car payload)))
                               (id (plist-get (cdr payload) :chart)))
                     (cmacs-lql--chart-free id))))
               :chart t :max-rows 500))
      (error (setf (cmacs-lql-dashboard-panel-running panel) nil
                   (cmacs-lql-dashboard-panel-error panel) (error-message-string err))
             (cmacs-lql-dashboard--show panel)))))

(defun cmacs-lql-dashboard--take (panel payload kind)
  "Put PAYLOAD, its answer, in PANEL; KIND is the kind its block asked for."
  (setf (cmacs-lql-dashboard-panel-ran panel) (current-time))
  (pcase (car payload)
    (:ok (let ((table (cmacs-lql-payload-table payload)))
           (setf (cmacs-lql-dashboard-panel-error panel) nil
                 (cmacs-lql-dashboard-panel-elapsed panel)
                 (plist-get (cdr payload) :elapsed)
                 (cmacs-lql-dashboard-panel-table panel) table
                 (cmacs-lql-dashboard-panel-chart panel)
                 (condition-case nil
                     (let ((chart (plist-get table :chart)))
                       (cond ((and chart kind) (cmacs-lql-chart-with chart (list :kind kind)))
                             (chart)
                             (kind (cmacs-lql-chart-from-rows
                                    (plist-get table :columns)
                                    (plist-get table :rows) (list :kind kind)))))
                   (cmacs-lql-error nil)))))
    (:error (setf (cmacs-lql-dashboard-panel-error panel) (cadr payload)))
    (_ nil))
  (cmacs-lql-dashboard--show panel))

(defun cmacs-lql-dashboard--arm ()
  "Wake up when the next panel is due."
  (when (timerp cmacs-lql-dashboard--timer)
    (cancel-timer cmacs-lql-dashboard--timer))
  (setq cmacs-lql-dashboard--timer nil)
  (let ((due (cl-loop for p in cmacs-lql-dashboard--panels
                      for at = (cmacs-lql-dashboard-panel-due p)
                      when (and at (not (cmacs-lql-dashboard-panel-running p)))
                      minimize at)))
    (when due
      (setq cmacs-lql-dashboard--timer
            (run-with-timer (max 0.5 (- due (float-time))) nil
                            #'cmacs-lql-dashboard--tick (current-buffer))))))

(defun cmacs-lql-dashboard--tick (buffer)
  "Run the panel of BUFFER that is due, when somebody can see it."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq cmacs-lql-dashboard--timer nil)
      (when cmacs-lql-dashboard-mode
        (cond
         ;; Out of sight: look again when a window shows it.
         ((not (get-buffer-window buffer 'visible)) nil)
         ((cl-some #'cmacs-lql-dashboard-panel-running cmacs-lql-dashboard--panels)
          nil)                          ; its callback arms
         ;; Edited since it was let run: nothing runs until it is read
         ;; again.
         ((not (equal (cmacs-lql-dashboard--hash) cmacs-lql-dashboard--trusted))
          (dolist (p cmacs-lql-dashboard--panels)
            (setf (cmacs-lql-dashboard-panel-error p)
                  "The queries changed.  M-x cmacs-lql-dashboard-refresh to read and run them.")
            (cmacs-lql-dashboard--show p)))
         (t
          (let ((panel (cl-find-if
                        (lambda (p) (let ((due (cmacs-lql-dashboard-panel-due p)))
                                      (and due (<= due (float-time)))))
                        (sort (copy-sequence cmacs-lql-dashboard--panels)
                              (lambda (a b)
                                (< (or (cmacs-lql-dashboard-panel-due a) 1.0e+20)
                                   (or (cmacs-lql-dashboard-panel-due b) 1.0e+20)))))))
            (if (and panel
                     (condition-case nil (progn (cmacs-lql--sources) t)
                       (cmacs-lql-busy nil)))
                (cmacs-lql-dashboard--run panel))
            (cmacs-lql-dashboard--arm))))))))

(defun cmacs-lql-dashboard--shown (window)
  "Start the panels of WINDOW's buffer again: somebody is looking."
  (with-current-buffer (window-buffer window)
    (when (and cmacs-lql-dashboard-mode (not cmacs-lql-dashboard--timer))
      (cmacs-lql-dashboard--arm))))

(defun cmacs-lql-dashboard--resized (window)
  "Draw the panels of WINDOW's buffer at their new size."
  (with-current-buffer (window-buffer window)
    (when cmacs-lql-dashboard-mode
      (dolist (p cmacs-lql-dashboard--panels) (cmacs-lql-dashboard--show p)))))

(defun cmacs-lql-dashboard--theme-changed (&rest _)
  "Draw every dashboard on screen in the new theme."
  (dolist (b (buffer-list))
    (when (buffer-local-value 'cmacs-lql-dashboard-mode b)
      (with-current-buffer b
        (dolist (p cmacs-lql-dashboard--panels) (cmacs-lql-dashboard--show p))))))

;;;; The mode

(defun cmacs-lql-dashboard--cloned ()
  "Forget the panels of the buffer this one was cloned from.
They are its own: killing the clone must not take them down."
  (setq cmacs-lql-dashboard--panels nil cmacs-lql-dashboard--timer nil
        cmacs-lql-dashboard-mode nil)
  (remove-hook 'kill-buffer-hook #'cmacs-lql-dashboard--stop t))

(defun cmacs-lql-dashboard--stop ()
  "Take this buffer's panels down."
  (when (timerp cmacs-lql-dashboard--timer)
    (cancel-timer cmacs-lql-dashboard--timer))
  (setq cmacs-lql-dashboard--timer nil)
  (dolist (p cmacs-lql-dashboard--panels)
    (when (and (cmacs-lql-dashboard-panel-running p)
               (integerp (cmacs-lql-dashboard-panel-request p)))
      (ignore-errors (cmacs-lql--cancel (cmacs-lql-dashboard-panel-request p))))
    (when (overlayp (cmacs-lql-dashboard-panel-overlay p))
      (delete-overlay (cmacs-lql-dashboard-panel-overlay p))))
  (setq cmacs-lql-dashboard--panels nil))

(defun cmacs-lql-dashboard--start ()
  "Put this buffer's panels up, if they may run."
  (cmacs-lql-dashboard--stop)
  (let ((found (cmacs-lql-dashboard-scan)) (n 0))
    (cond
     ((null found) (message "No LQL panels here: #+begin_lql :live 5m"))
     ((cmacs-lql-dashboard--may-run-p found)
      (pcase-dolist (`(,_ ,end ,props) found)
        (push (cmacs-lql-dashboard--panel-make
               :query (plist-get props :query) :every (plist-get props :every)
               :height (plist-get props :height) :title (plist-get props :title)
               :kind (plist-get props :kind)
               :overlay (make-overlay end end nil t nil)
               ;; Not all at once: one query runs at a time anyway.
               :due (+ (float-time) (* 0.1 (cl-incf n))))
              cmacs-lql-dashboard--panels))
      (setq cmacs-lql-dashboard--panels (nreverse cmacs-lql-dashboard--panels))
      (dolist (p cmacs-lql-dashboard--panels) (cmacs-lql-dashboard--show p))
      (cmacs-lql-dashboard--arm))
     (t (message "This dashboard was not let run")))))

;;;###autoload
(define-minor-mode cmacs-lql-dashboard-mode
  "Draw this Org buffer's LQL blocks as live charts, under themselves.
The file is not changed.  The first time, and whenever its queries have
changed, you are shown them and asked."
  :lighter " LQL-live"
  (if cmacs-lql-dashboard-mode
      (progn
        (cmacs-lql--ensure)
        (add-hook 'window-buffer-change-functions #'cmacs-lql-dashboard--shown nil t)
        (add-hook 'window-size-change-functions #'cmacs-lql-dashboard--resized nil t)
        (add-hook 'kill-buffer-hook #'cmacs-lql-dashboard--stop nil t)
        (add-hook 'clone-indirect-buffer-hook #'cmacs-lql-dashboard--cloned nil t)
        (add-hook 'change-major-mode-hook #'cmacs-lql-dashboard--stop nil t)
        (add-hook 'enable-theme-functions #'cmacs-lql-dashboard--theme-changed)
        (cmacs-lql-dashboard--start))
    (remove-hook 'window-buffer-change-functions #'cmacs-lql-dashboard--shown t)
    (remove-hook 'window-size-change-functions #'cmacs-lql-dashboard--resized t)
    (cmacs-lql-dashboard--stop)))

(defun cmacs-lql-dashboard-refresh ()
  "Read this buffer's panels again and run them all."
  (interactive)
  (if cmacs-lql-dashboard-mode
      (cmacs-lql-dashboard--start)
    (cmacs-lql-dashboard-mode 1)))

(defcustom cmacs-lql-dashboard-auto nil
  "Non-nil turns the mode on in an Org file you have let run before.
Never in one you have not: opening a file asks nothing and runs nothing."
  :type 'boolean)

(defun cmacs-lql-dashboard-maybe ()
  "Turn the mode on when `cmacs-lql-dashboard-auto' and this file allow it."
  (when (and cmacs-lql-dashboard-auto buffer-file-name
             (not (cmacs-lql-dashboard--agent-p))
             (cmacs-lql-available-p)
             (cmacs-lql-dashboard-scan)
             (cmacs-lql-dashboard--remembered-p (cmacs-lql-dashboard--hash)))
    (cmacs-lql-dashboard-mode 1)))

(add-hook 'org-mode-hook #'cmacs-lql-dashboard-maybe)

;;;; Into the file, when asked

(defun cmacs-lql-dashboard-snapshot ()
  "Write the panel at point into the file: its chart as a link, or its table.
The chart goes into the directory NAME-charts beside the file, and the
link after the block.  This is the only thing here that changes a file."
  (interactive)
  (let* ((block (cl-find-if (lambda (b) (<= (car b) (point) (1+ (cadr b))))
                            (cmacs-lql-dashboard-scan)))
         (panel (or (and block
                         (cl-find (cadr block) cmacs-lql-dashboard--panels
                                  :key (lambda (p) (overlay-start
                                                    (cmacs-lql-dashboard-panel-overlay p)))))
                    (user-error "No panel here")))
         (end (overlay-start (cmacs-lql-dashboard-panel-overlay panel)))
         (chart (cmacs-lql-dashboard-panel-chart panel)))
    (unless (cmacs-lql-dashboard-panel-ran panel) (user-error "It has not run yet"))
    (save-excursion
      (goto-char end)
      (if chart
          (let* ((base (or buffer-file-name (user-error "This buffer has no file")))
                 (dir (concat (file-name-sans-extension base) "-charts/"))
                 (file (expand-file-name
                        (format-time-string "%Y-%m-%d_%H%M%S.svg") dir)))
            (make-directory dir t)
            (with-temp-file file
              (setq buffer-file-coding-system 'utf-8-unix)
              (insert (car (cmacs-lql-chart-svg
                            chart (* 10 cmacs-lql-dashboard-width)
                            (* 20 (cmacs-lql-dashboard-panel-height panel))))))
            (insert (format "\n[[file:%s]]"
                            (file-relative-name file (file-name-directory base)))))
        (let ((table (cmacs-lql-dashboard-panel-table panel)))
          (insert "\n| " (mapconcat #'car (plist-get table :columns) " | ") " |\n|-\n"
                  (mapconcat (lambda (row)
                               (concat "| "
                                       (mapconcat (lambda (v)
                                                    (string-replace
                                                     "|" "\\vert{}"
                                                     (cond ((null v) "") ((eq v :false) "false")
                                                           (t (format "%s" v)))))
                                                  row " | ")
                                       " |"))
                             (plist-get table :rows) "\n")))))))

;;;; Ready-made panels

(defvar cmacs-lql-dashboard-panels
  '(("where the time went today" .
     "#+begin_lql :live 5m :height 12 :title \"Today, by application\"
fetch activity | filter time > start_of_day(now())
| summarize minutes = sum(duration) / 1m, by: app
| sort minutes DESC | limit 8 | chart hbar, x: app, y: minutes
#+end_lql")
    ("commits per day" .
     "#+begin_lql :live 1h :height 10 :title \"Commits, last 30 days\"
git_log since: \"30 days ago\"
| summarize commits = count(), by: {day = start_of_day(author_time)}
| sort day | chart bar, x: day, y: commits
#+end_lql")
    ("programs that crashed" .
     "#+begin_lql :live 10m :height 8 :title \"Crashes, last 7 days\"
coredumps since: 7d
| summarize crashes = count(), by: exe | sort crashes DESC | limit 8
| chart hbar, x: exe, y: crashes
#+end_lql")
    ("what the fleet cost" .
     "#+begin_lql :live 1m :height 10 :title \"Fleet spend\"
fetch clawt_usage | sort cost DESC | limit 10 | chart hbar, x: name, y: cost
#+end_lql")
    ("what is left of the plans" .
     "#+begin_lql :live 2m :height 12 :title \"Plan allowances\"
fetch clawt_allowance_history | chart line, x: time, y: used_percent, by: window, y_min: 0, y_max: 100
#+end_lql")
    ("buffers by size" .
     "#+begin_lql :live 30s :height 10 :title \"Buffers\"
fetch buffers | summarize bytes = sum(size), by: mode
| sort bytes DESC | limit 8 | chart hbar, x: mode, y: bytes
#+end_lql"))
  "Panels `cmacs-lql-dashboard-insert' offers: (NAME . TEXT).")

(defun cmacs-lql-dashboard-insert (name)
  "Insert the ready-made panel NAME at point.  It runs when you let it."
  (interactive (list (completing-read "Panel: " cmacs-lql-dashboard-panels nil t)))
  (unless (bolp) (insert "\n"))
  (insert (or (cdr (assoc name cmacs-lql-dashboard-panels))
              (user-error "No panel called %s" name))
          "\n"))

(provide 'cmacs-lql-dashboard)

;;; cmacs-lql-dashboard.el ends here
