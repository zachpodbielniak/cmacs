;;; cmacs-gnuseye-history.el --- GNU's Eye disk time-series store  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; A bounded, append-only on-disk log of compact per-layer position snapshots,
;; captured (throttled) off the reindex hook.  It is the basis for long replay
;; (days/weeks) and backtesting — the in-memory replay ring only spans minutes.
;; Each record is one `prin1' form per line: (TS LAYER ENTS) where ENTS is a
;; vector of [id lat lon kind label] (no :trail/:data, to bound size).

;;; Code:

(require 'cl-lib)
(require 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-history-enabled t
  "Capture a disk history of layer positions for long replay/backtesting."
  :type 'boolean :group 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-history-interval 60.0
  "Minimum seconds between captured history snapshots."
  :type 'number :group 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-history-cap 600
  "Maximum entities captured per layer per snapshot."
  :type 'integer :group 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-history-max-lines 60000
  "Number of snapshot lines to keep in the log.
The oldest are dropped, by a child process, once the log has a tenth more
than this (and at least 2000 lines more)."
  :type 'integer :group 'cmacs-gnuseye)

(defvar cmacs-gnuseye-history--last 0.0)

(defun cmacs-gnuseye-history-file ()
  "Path of the history log under the gnuseye cache dir."
  (expand-file-name "cmacs/gnuseye/history.eld"
                    (or (getenv "XDG_CACHE_HOME") "~/.cache")))

(defun cmacs-gnuseye-history--compact (e)
  (vector (format "%s" (plist-get e :id))
          (plist-get e :lat) (plist-get e :lon)
          (plist-get e :kind) (or (plist-get e :label) "")))

(defvar cmacs-gnuseye-history--lines nil
  "Number of lines in the log as far as this session knows, or nil.
Counted once by a child process, then kept up as lines are appended.")
(defvar cmacs-gnuseye-history--trimming nil
  "The process that counts and trims the log, while it runs.")

(defun cmacs-gnuseye-history--slack ()
  "How many lines over the cap the log may grow before it is trimmed.
A trim copies everything it keeps, so it must be rare."
  (max 2000 (/ cmacs-gnuseye-history-max-lines 10)))

(defun cmacs-gnuseye-history--capture ()
  "Append a snapshot of enabled layers' positions to the disk log (throttled)."
  (let ((now (float-time)))
    (when (and cmacs-gnuseye-history-enabled
               (>= (- now cmacs-gnuseye-history--last)
                   cmacs-gnuseye-history-interval))
      (setq cmacs-gnuseye-history--last now)
      (let ((file (cmacs-gnuseye-history-file)) (lines nil)
            ;; One record is one line, whatever is in a label.
            (print-escape-newlines t) (print-length nil) (print-level nil))
        (maphash
         (lambda (name ents)
           ;; Transient layers (wind particles) are synthetic -- not history.
           (when (and ents (not (cmacs-gnuseye--layer-transient-p name)))
             (push (prin1-to-string
                    (list now name
                          (vconcat (mapcar #'cmacs-gnuseye-history--compact
                                           (seq-take ents
                                                     cmacs-gnuseye-history-cap)))))
                   lines)))
         cmacs-gnuseye--layer-entities)
        (when lines
          (ignore-errors
            (make-directory (file-name-directory file) t)
            (let ((coding-system-for-write 'utf-8-unix))
              (write-region (concat (mapconcat #'identity (nreverse lines) "\n")
                                    "\n")
                            nil file t 'silent))
            (when cmacs-gnuseye-history--lines
              (cl-incf cmacs-gnuseye-history--lines (length lines)))
            (cmacs-gnuseye-history--maybe-trim file)))))))

(defun cmacs-gnuseye-history--maybe-trim (file)
  "Have FILE cut to its last `cmacs-gnuseye-history-max-lines' lines if due.
The log can be hundreds of megabytes, so it is never read here: a child
process counts it once a session, and copies its tail when it has outgrown
the cap by `cmacs-gnuseye-history--slack'."
  (when (and (not (process-live-p cmacs-gnuseye-history--trimming))
             (or (null cmacs-gnuseye-history--lines)
                 (> cmacs-gnuseye-history--lines
                    (+ cmacs-gnuseye-history-max-lines
                       (cmacs-gnuseye-history--slack)))))
    (let* ((attrs (file-attributes file))
           (size (file-attribute-size attrs))
           (tmp (concat file ".trim"))
           (old (file-attribute-modification-time (file-attributes tmp)))
           (default-directory "/"))
      ;; A fresh .trim file belongs to another Emacs that is at it now.
      (when (and attrs
                 (or (null old) (> (float-time (time-since old)) 600)))
        (setq cmacs-gnuseye-history--trimming
              (make-process
               :name "gnuseye-history-trim" :noquery t
               :buffer (generate-new-buffer " *gnuseye-history-trim*" t)
               :connection-type 'pipe
               :command
               (list "sh" "-c"
                     (concat
                      "n=$(head -c \"$2\" <\"$1\" | wc -l) || exit 1; "
                      "if [ \"$n\" -gt \"$4\" ]; then "
                      "head -c \"$2\" <\"$1\" | tail -n \"$3\" >\"$5\" "
                      "|| exit 1; echo cut \"$3\"; else echo all \"$n\"; fi")
                     "sh" file (number-to-string size)
                     (number-to-string cmacs-gnuseye-history-max-lines)
                     (number-to-string (+ cmacs-gnuseye-history-max-lines
                                          (cmacs-gnuseye-history--slack)))
                     tmp)
               :sentinel
               (lambda (proc _event)
                 (unless (process-live-p proc)
                   (cmacs-gnuseye-history--trimmed
                    proc file tmp size
                    (file-attribute-inode-number attrs))))))))))

(defun cmacs-gnuseye-history--trimmed (proc file tmp size inode)
  "Take the result of the trim process PROC for FILE.
TMP holds the kept tail of the first SIZE bytes; what was appended since
is added to it, and it then replaces FILE -- unless FILE is no longer the
one with INODE, because another Emacs trimmed it meanwhile."
  (let ((out (with-current-buffer (process-buffer proc) (buffer-string)))
        (ok (and (eq (process-status proc) 'exit)
                 (zerop (process-exit-status proc)))))
    (kill-buffer (process-buffer proc))
    (cond
     ((not (and ok (string-match "\\(cut\\|all\\) +\\([0-9]+\\)" out)))
      ;; Do not try again at every capture.
      (setq cmacs-gnuseye-history--lines 0)
      (ignore-errors (delete-file tmp)))
     (t
      (let ((n (string-to-number (match-string 2 out)))
            (cut (equal (match-string 1 out) "cut"))
            (at size) more)
        (setq cmacs-gnuseye-history--lines n)
        (condition-case nil
            (if (not cut)
                (setq cmacs-gnuseye-history--lines
                      (+ n (cmacs-gnuseye-history--count-from file size)))
              (while (progn
                       (setq more (file-attribute-size (file-attributes file)))
                       (and (equal inode (file-attribute-inode-number
                                          (file-attributes file)))
                            more (> more at)))
                (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally file nil at more)
                  (cl-incf cmacs-gnuseye-history--lines
                           (count-lines (point-min) (point-max)))
                  (let ((coding-system-for-write 'no-conversion))
                    (write-region nil nil tmp t 'silent)))
                (setq at more))
              (if (equal inode (file-attribute-inode-number
                                (file-attributes file)))
                  (progn (set-file-modes tmp (file-modes file))
                         (rename-file tmp file t))
                (delete-file tmp)
                (setq cmacs-gnuseye-history--lines nil)))
          (error (ignore-errors (delete-file tmp)))))))))

(defun cmacs-gnuseye-history--count-from (file offset)
  "Number of lines in FILE after byte OFFSET (the few appended lately)."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file nil offset)
    (count-lines (point-min) (point-max))))

;;;; Reading: by position, never the whole log

(defconst cmacs-gnuseye-history--record-re
  "^(\\([0-9][0-9.e+]*\\) [^][() \n]+ \\["
  "What a record starts with; group 1 is its time stamp.")

(defun cmacs-gnuseye-history--record-from (file pos size)
  "Return (OFFSET . TS) of the first record of FILE that starts after POS.
At POS 0 that is the first record.  SIZE is the size of FILE."
  (let ((chunk 65536) (from (max 0 (1- pos))) found)
    (while (and (not found) (< from size))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file nil from
                                        (min size (+ from chunk)))
        (goto-char (point-min))
        (unless (zerop from) (forward-line 1))
        (cond
         ((re-search-forward cmacs-gnuseye-history--record-re nil t)
          (setq found (cons (+ from (1- (match-beginning 0)))
                            (string-to-number (match-string 1)))))
         ((>= (+ from chunk) size) (setq from size))
         (t (setq chunk (* 2 chunk))))))
    found))

(defun cmacs-gnuseye-history--seek (file since size)
  "Return a byte offset of FILE before the first record not older than SINCE.
The log is in time order, so this halves it instead of reading it."
  (let ((lo 0) (hi size))
    (while (> (- hi lo) 262144)
      (let* ((mid (/ (+ lo hi) 2))
             (rec (cmacs-gnuseye-history--record-from file mid size)))
        (if (or (null rec) (>= (cdr rec) since) (>= (car rec) hi))
            (setq hi mid)
          (setq lo (car rec)))))
    lo))

(defun cmacs-gnuseye-history-load (since until &optional layer)
  "Return snapshots (TS LAYER ENTS) with SINCE <= TS <= UNTIL.
LAYER, if non-nil, restricts to that layer symbol.  ENTS is the stored
vector of [id lat lon kind label].  Only the part of the log that covers
the window is read."
  (let* ((file (cmacs-gnuseye-history-file))
         (size (file-attribute-size (file-attributes file)))
         (chunk (* 8 1024 1024))
         out)
    (when (and size (> size 0) (file-readable-p file))
      ;; Two sessions may write a few seconds out of order.
      (let ((pos (cmacs-gnuseye-history--seek file (- since 120) size))
            (late (+ until 120)) (done nil))
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (while (not done)
            (goto-char (point-max))
            (let ((end (min size (+ pos chunk))))
              (when (> end pos)
                (insert-file-contents-literally file nil pos end))
              (setq pos end))
            (goto-char (point-min))
            (let (start)
              ;; A record ends where the next one starts, or at the end.
              (while (and (not done)
                          (setq start (and (re-search-forward
                                            cmacs-gnuseye-history--record-re
                                            nil t)
                                           (match-beginning 0))))
                (let* ((ts (string-to-number (match-string 1)))
                       (end (or (and (save-excursion
                                       (and (re-search-forward
                                             cmacs-gnuseye-history--record-re
                                             nil t)
                                            (match-beginning 0))))
                                (and (>= pos size) (point-max)))))
                  (cond
                   ((> ts late) (setq done t))
                   ((null end)
                    ;; Cut off by the chunk: keep it for the next one.
                    (goto-char (point-max))
                    (delete-region (point-min) start)
                    (goto-char (point-max)))
                   (t
                    (when (<= since ts until)
                      (let ((rec (ignore-errors
                                   (car (read-from-string
                                         (decode-coding-string
                                          (buffer-substring start end)
                                          'utf-8))))))
                        (when (and (consp rec) (numberp (car rec))
                                   (or (null layer) (eq (nth 1 rec) layer)))
                          (push rec out))))
                    (goto-char end)
                    (when (= end (point-max)) (erase-buffer)))))))
            (when (>= pos size) (setq done t))))))
    (nreverse out)))

(defun cmacs-gnuseye-history-span ()
  "Return (OLDEST . NEWEST) timestamps in the log, or nil if empty."
  (let* ((file (cmacs-gnuseye-history-file))
         (size (file-attribute-size (file-attributes file)))
         (first (and size (file-readable-p file)
                     (cmacs-gnuseye-history--record-from file 0 size)))
         (back 65536) last)
    (when first
      (while (null last)
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally file nil (max 0 (- size back)) size)
          (goto-char (point-max))
          (when (re-search-backward cmacs-gnuseye-history--record-re nil t)
            (setq last (string-to-number (match-string 1)))))
        (setq back (* 2 back)))
      (cons (cdr first) last))))

;;;###autoload
(defun cmacs-gnuseye-history-enable ()
  "Start capturing the disk history (subscribe to the reindex hook)."
  (add-hook 'cmacs-gnuseye--reindex-functions #'cmacs-gnuseye-history--capture))

(when cmacs-gnuseye-history-enabled
  (cmacs-gnuseye-history-enable))

(provide 'cmacs-gnuseye-history)
;;; cmacs-gnuseye-history.el ends here
