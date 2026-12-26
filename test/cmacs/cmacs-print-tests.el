;;; cmacs-print-tests.el --- Tests for cmacs-print  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs-print)

;;; ---------------------------------------------------------------------
;;; Title sanitisation
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-print-sanitise-passthrough ()
  "Already-safe strings round-trip unchanged."
  (should (equal (cmacs-print--sanitise-title "receipt-2026-05-02")
                 "receipt-2026-05-02")))

(ert-deftest cmacs-print-sanitise-spaces ()
  "Spaces collapse to single underscores."
  (should (equal (cmacs-print--sanitise-title "Q1 financial report")
                 "Q1_financial_report")))

(ert-deftest cmacs-print-sanitise-shell-metas ()
  "Shell metacharacters are stripped — they cannot survive into the
elisp form built by the CUPS backend."
  (should (equal (cmacs-print--sanitise-title "evil$(rm -rf /).pdf")
                 "evil_rm_-rf_.pdf")))

(ert-deftest cmacs-print-sanitise-leading-trailing-underscores ()
  "Leading and trailing fill chars are trimmed."
  (should (equal (cmacs-print--sanitise-title "  ★boom★  ") "boom")))

(ert-deftest cmacs-print-sanitise-empty ()
  "Empty / all-stripped input falls back to \"untitled\"."
  (should (equal (cmacs-print--sanitise-title "")           "untitled"))
  (should (equal (cmacs-print--sanitise-title "★★★★")       "untitled"))
  (should (equal (cmacs-print--sanitise-title nil)          "untitled")))

(ert-deftest cmacs-print-sanitise-length-cap ()
  "Result is capped at 80 characters."
  (let ((s (make-string 200 ?a)))
    (should (<= (length (cmacs-print--sanitise-title s)) 80))))

;;; ---------------------------------------------------------------------
;;; PNG dimension parsing
;;; ---------------------------------------------------------------------

(defconst cmacs-print-tests--png-1x1
  ;; Smallest valid PNG: 1×1 black pixel.  Hand-crafted bytes; the
  ;; parser only inspects the IHDR width/height fields, which are at
  ;; offsets 16 (W) and 20 (H), each big-endian uint32.  The CRCs and
  ;; IDAT length here are arbitrary — the parser doesn't verify them.
  (concat
   ;; signature
   "\x89PNG\r\n\x1a\n"
   ;; IHDR chunk: length=13 type="IHDR"
   "\x00\x00\x00\x0dIHDR"
   ;; width=1, height=1
   "\x00\x00\x00\x01\x00\x00\x00\x01"
   ;; bit-depth=8 colour-type=0 compression=0 filter=0 interlace=0
   "\x08\x00\x00\x00\x00"
   ;; placeholder CRC; not validated
   "\x00\x00\x00\x00")
  "24-byte PNG prefix sufficient for the dimension parser.")

(ert-deftest cmacs-print-png-dimensions-1x1 ()
  "Parser reads 1×1 IHDR fields."
  (let ((tmp (make-temp-file "cmacs-print-test-" nil ".png")))
    (unwind-protect
        (progn
          (with-temp-file tmp
            (set-buffer-multibyte nil)
            (insert cmacs-print-tests--png-1x1))
          (should (equal (cmacs-print--png-dimensions tmp) '(1 . 1))))
      (delete-file tmp))))

(ert-deftest cmacs-print-png-dimensions-1240x1754 ()
  "Parser reads canonical A4-at-150-DPI dimensions."
  (let ((tmp (make-temp-file "cmacs-print-test-" nil ".png")))
    (unwind-protect
        (progn
          (with-temp-file tmp
            (set-buffer-multibyte nil)
            (insert "\x89PNG\r\n\x1a\n")
            (insert "\x00\x00\x00\x0dIHDR")
            ;; 1240 = 0x000004D8, 1754 = 0x000006DA
            (insert "\x00\x00\x04\xd8\x00\x00\x06\xda")
            (insert "\x08\x00\x00\x00\x00\x00\x00\x00\x00"))
          (should (equal (cmacs-print--png-dimensions tmp) '(1240 . 1754))))
      (delete-file tmp))))

(ert-deftest cmacs-print-png-dimensions-bad-magic ()
  "Non-PNG file returns nil."
  (let ((tmp (make-temp-file "cmacs-print-test-")))
    (unwind-protect
        (progn
          (with-temp-file tmp (insert "not a png file"))
          (should (null (cmacs-print--png-dimensions tmp))))
      (delete-file tmp))))

(ert-deftest cmacs-print-png-dimensions-missing-file ()
  "Missing path returns nil rather than signalling."
  (should (null (cmacs-print--png-dimensions
                 "/nonexistent/path/file.png"))))

;;; ---------------------------------------------------------------------
;;; Org doc generation (golden output)
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-print-write-org-shape ()
  "Generated org references siblings (page-NNN.png, source.pdf) by
bare basename — the org file lives inside the per-print directory."
  (let* ((dir (make-temp-file "cmacs-print-test-" t))
         (org-path (expand-file-name "index.org" dir))
         (cmacs-print-dpi 150))
    (unwind-protect
        (progn
          (cmacs-print--write-org org-path 2 "source.pdf" "Receipt")
          (with-temp-buffer
            (insert-file-contents org-path)
            (let ((s (buffer-string)))
              (should (string-match-p "^#\\+TITLE: Receipt$" s))
              (should (string-match-p
                       "^#\\+CMACS_PRINT_SOURCE: source\\.pdf$" s))
              (should (string-match-p "^#\\+CMACS_PRINT_DPI: 150$" s))
              (should (string-match-p "^#\\+STARTUP: showall inlineimages$" s))
              (should (string-match-p "^\\* Page 1$" s))
              (should (string-match-p "^\\* Page 2$" s))
              (should (string-match-p
                       ":CMACS_PRINT_IMAGE: page-001\\.png" s))
              (should (string-match-p
                       "\\[\\[file:page-002\\.png\\]\\]" s))
              ;; Make sure no stray <stem>/ prefix leaks back in.
              (should-not (string-match-p "/page-00" s)))))
      (delete-directory dir t))))

(ert-deftest cmacs-print-write-org-no-pdf ()
  "When source-pdf-rel is nil, no #+CMACS_PRINT_SOURCE line is emitted."
  (let* ((dir (make-temp-file "cmacs-print-test-" t))
         (org-path (expand-file-name "index.org" dir)))
    (unwind-protect
        (progn
          (cmacs-print--write-org org-path 1 nil "Only Org")
          (with-temp-buffer
            (insert-file-contents org-path)
            (let ((s (buffer-string)))
              (should-not (string-match-p "#\\+CMACS_PRINT_SOURCE" s))
              (should (string-match-p "^\\* Page 1$" s))
              (should (string-match-p
                       "\\[\\[file:page-001\\.png\\]\\]" s)))))
      (delete-directory dir t))))

;;; ---------------------------------------------------------------------
;;; Page renaming
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-print-rename-pages-zero-pads ()
  "Unpadded `page-1.png' files become `page-001.png'."
  (let* ((dir (make-temp-file "cmacs-print-test-" t)))
    (unwind-protect
        (progn
          (dotimes (i 12)
            (with-temp-file (expand-file-name
                             (format "page-%d.png" (1+ i)) dir)
              (insert "")))
          (cmacs-print--rename-pages dir)
          (let ((files (directory-files dir nil "\\.png\\'")))
            (should (= (length files) 12))
            (should (member "page-001.png" files))
            (should (member "page-009.png" files))
            (should (member "page-010.png" files))
            (should (member "page-012.png" files))))
      (delete-directory dir t))))

;;; ---------------------------------------------------------------------
;;; Spool-name title extraction
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-print-title-from-spool-name-strips-prefix ()
  "Backend-prefixed spool path collapses to the embedded title."
  (should (equal
           (cmacs-print--title-from-spool-name
            "/tmp/cmacs-print-1000/20260502-185347-job2-Receipt.pdf")
           "Receipt")))

(ert-deftest cmacs-print-title-from-spool-name-passthrough ()
  "Plain filenames (interactive M-x) keep their basename."
  (should (equal
           (cmacs-print--title-from-spool-name "/tmp/just-a-doc.pdf")
           "just-a-doc")))

(ert-deftest cmacs-print-title-from-spool-name-multi-digit-job ()
  "Multi-digit job IDs strip cleanly."
  (should (equal
           (cmacs-print--title-from-spool-name
            "/tmp/cmacs-print-1000/20260502-235959-job12345-Long_Title.pdf")
           "Long_Title")))

;;; ---------------------------------------------------------------------
;;; Defcustom defaults
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-print-defaults ()
  "Default option values match the documented contract."
  (should (member 'org cmacs-print-output-formats))
  (should (member 'pdf cmacs-print-output-formats))
  (should (integerp cmacs-print-dpi))
  (should (>= cmacs-print-dpi 72))
  (should (integerp cmacs-print-max-pages))
  (should (eq cmacs-print-auto-open t)))

;;; ---------------------------------------------------------------------
;;; Spool directory ownership
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-print-spool-dir-accepts-own-private-directory ()
  "A 0700 directory we own passes; the watcher may attach."
  (let ((dir (make-temp-file "cmacs-print-spool" t)))
    (unwind-protect
        (progn
          (set-file-modes dir #o700)
          (should (cmacs-print--spool-dir-safe-p dir))
          (let ((cmacs-print-spool-dir dir))
            (should (equal (cmacs-print--ensure-spool-dir) dir))))
      (delete-directory dir t))))

(ert-deftest cmacs-print-spool-dir-rejects-symlink-and-loose-modes ()
  "A symlink, or group/world bits, is refused rather than adopted.

/tmp is world-writable, so whoever creates /tmp/cmacs-print-<uid>
first owns it; auto-importing from a directory another user prepared
is the thing this check exists to stop."
  (let* ((real (make-temp-file "cmacs-print-real" t))
         (link (concat (make-temp-file "cmacs-print-link") "-l")))
    (unwind-protect
        (progn
          (set-file-modes real #o700)
          (make-symbolic-link real link)
          (should-not (cmacs-print--spool-dir-safe-p link))
          (let ((cmacs-print-spool-dir link))
            (should-error (cmacs-print--ensure-spool-dir)))
          (set-file-modes real #o755)
          (should-not (cmacs-print--spool-dir-safe-p real))
          (let ((cmacs-print-spool-dir real))
            (should-error (cmacs-print--ensure-spool-dir))))
      (ignore-errors (delete-file link))
      (ignore-errors (delete-file (substring link 0 -2)))
      (delete-directory real t))))

;;; ---------------------------------------------------------------------
;;; An original goes only when its import has succeeded
;;; ---------------------------------------------------------------------

(defmacro cmacs-print-tests--with-target (jobs &rest body)
  "Run BODY with scratch directories and the rasteriser under test control.
JOBS collects (PDF JOB-DIR ON-SUCCESS ON-ERROR) for each rendering asked
for; `target' and `spool' are the directories."
  (declare (indent 1) (debug t))
  `(let* ((target (make-temp-file "cmacs-print-target" t))
          (spool (make-temp-file "cmacs-print-spool" t))
          (cmacs-print-target-dir target)
          (cmacs-print-spool-dir spool)
          (cmacs-print-auto-open nil)
          (cmacs-print-output-formats '(org pdf))
          (cmacs-print--processed-files (make-hash-table :test 'equal)))
     (unwind-protect
         (cl-letf (((symbol-function 'cmacs-print--rasterize-async)
                    (lambda (&rest args) (push args ,jobs)))
                   ((symbol-function 'cmacs-print--open) #'ignore))
           ,@body)
       (delete-directory target t)
       (delete-directory spool t))))

(defun cmacs-print-tests--pdf (dir name)
  "Make a file NAME in DIR, and DIR; return its path."
  (make-directory dir t)
  (let ((file (expand-file-name name dir)))
    (with-temp-file file (insert "%PDF-1.4 " name))
    file))

(ert-deftest cmacs-print-reprocess-inbox-keeps-the-pdf-until-imported ()
  "The PDF is still there for the rasteriser, and gone after success only."
  (let (jobs)
    (cmacs-print-tests--with-target jobs
      (let ((good (cmacs-print-tests--pdf (expand-file-name "inbox" target) "good.pdf"))
            (bad (cmacs-print-tests--pdf (expand-file-name "inbox" target) "bad.pdf")))
        (cmacs-print-reprocess-inbox)
        (should (= 2 (length jobs)))
        (should (file-exists-p good))
        (should (file-exists-p bad))
        (funcall (nth 2 (assoc good jobs)) 1)
        (funcall (nth 3 (assoc bad jobs)) "broken")
        (should-not (file-exists-p good))
        (should (file-exists-p bad))
        ;; One import on disk, and nothing left of the failed one.
        (should (= 1 (length (directory-files-recursively target "\\`index\\.org\\'"))))
        (should-not (file-exists-p (nth 1 (assoc bad jobs))))))))

(ert-deftest cmacs-print-failed-spooled-job-goes-to-the-inbox ()
  "A print that cannot be imported is set aside, not deleted."
  (let (jobs)
    (cmacs-print-tests--with-target jobs
      (let ((pdf (cmacs-print-tests--pdf spool "job.pdf")))
        (cmacs-print-import-pdf pdf)
        ;; No pages is a failure too.
        (funcall (nth 2 (car jobs)) 0)
        (should-not (file-exists-p pdf))
        (should (file-exists-p (expand-file-name "inbox/job.pdf" target)))))))

(ert-deftest cmacs-print-import-leaves-the-users-own-pdf ()
  "The target directory is called cmacs-print too; it is not a spool."
  (let (jobs)
    (cmacs-print-tests--with-target jobs
      (let* ((cmacs-print-target-dir (expand-file-name "cmacs-print" target))
             (pdf (cmacs-print-tests--pdf
                   (expand-file-name "some-job" cmacs-print-target-dir) "source.pdf")))
        (cmacs-print-import-pdf pdf)
        (funcall (nth 2 (car jobs)) 1)
        (should (file-exists-p pdf))))))

(ert-deftest cmacs-print-jobs-with-one-name-do-not-share-a-directory ()
  (let (jobs)
    (cmacs-print-tests--with-target jobs
      (let ((a (cmacs-print--make-job-dir target "stem"))
            (b (cmacs-print--make-job-dir target "stem")))
        (should-not (equal a b))
        (should (file-directory-p b))
        (should (null jobs))))))

(ert-deftest cmacs-print-drain-returns-when-idle-and-takes-late-prints ()
  "The drain service ends soon after the last print instead of sitting there."
  (let (jobs)
    (cmacs-print-tests--with-target jobs
      (set-file-modes spool #o700)
      (cmacs-print-tests--pdf spool "one.pdf")
      (let ((start (float-time)))
        ;; A second print arrives while the first drain is still going.
        (run-at-time 0.3 nil (lambda () (cmacs-print-tests--pdf spool "two.pdf")))
        (should (cmacs-print-drain-and-wait 30 1))
        (should (< (- (float-time) start) 10))
        (should (= 2 (length jobs))))))
  ;; And that is what the unit runs.
  (let ((unit (expand-file-name "cmacs/print/cmacs-print-drain.service.in"
                                source-directory)))
    (skip-unless (file-exists-p unit))
    (with-temp-buffer
      (insert-file-contents unit)
      (should (search-forward "cmacs-print-drain-and-wait" nil t)))))

;;; ---------------------------------------------------------------------
;;; One job, one import
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-print-a-job-is-imported-by-one-process-only ()
  "The original stays until it is rendered, so it is claimed first."
  (let (jobs)
    (cmacs-print-tests--with-target jobs
      (set-file-modes spool #o700)
      (let ((pdf (cmacs-print-tests--pdf spool "20260101-000000-job7-Bill.pdf")))
        (cmacs-print-drain-spool)
        (should (= 1 (length jobs)))
        (should (file-exists-p (caar jobs)))
        ;; The systemd drain: another process, with a table of its own.
        (let ((cmacs-print--processed-files (make-hash-table :test 'equal)))
          (cmacs-print-drain-spool)
          (cmacs-print--import-claimed pdf))
        (should (= 1 (length jobs)))
        ;; A failure sets it aside under its own name.
        (funcall (nth 3 (car jobs)) "broken")
        (should (file-exists-p
                 (expand-file-name "inbox/20260101-000000-job7-Bill.pdf"
                                   target)))))))

(ert-deftest cmacs-print-a-dead-process-gives-its-job-back ()
  (let ((dead (let ((p (make-process :name "x" :command '("true"))))
                (prog1 (process-id p)
                  (while (process-live-p p) (accept-process-output p 0.1)))))
        jobs)
    (cmacs-print-tests--with-target jobs
      (set-file-modes spool #o700)
      (cmacs-print-tests--pdf spool (format ".import-%d-a.pdf" dead))
      (cmacs-print-tests--pdf spool ".import-1-b.pdf")
      (cmacs-print-drain-spool)
      (should (= 1 (length jobs)))
      (should (string-suffix-p "-a.pdf" (caar jobs)))
      (should (file-exists-p (expand-file-name ".import-1-b.pdf" spool))))))

;;; ---------------------------------------------------------------------
;;; The shell halves
;;; ---------------------------------------------------------------------

(defun cmacs-print-tests--script (name)
  "The path of the script NAME, or skip."
  (let ((file (expand-file-name (concat "cmacs/print/" name)
                                source-directory)))
    (unless (file-exists-p file)
      (ert-skip (format "no %s" file)))
    file))

(ert-deftest cmacs-print-backend-does-not-follow-the-users-symlinks ()
  "The CUPS backend is root; the user owns the spool it delivers to.
It wrote and chowned a predictable name in there, which the user could
have made a symlink to any file.  A copy of it runs here, as us, with
`/tmp' and the clock replaced."
  (let* ((source (cmacs-print-tests--script "cmacs-print"))
         (tmp (make-temp-file "cmacs-print-root" t))
         (spool (expand-file-name (format "cmacs-print-%d" (user-uid)) tmp))
         (victim (expand-file-name "victim" tmp))
         (elsewhere (expand-file-name "elsewhere" tmp))
         (backend (expand-file-name "backend" tmp))
         (process-environment
          (cons (format "PATH=%s:%s" tmp (getenv "PATH"))
                process-environment))
         (name "20260101-000000-job3-Title.pdf")
         (run (lambda ()
                (with-temp-buffer
                  (insert "%PDF new")
                  (call-process-region (point-min) (point-max) "sh" nil nil
                                       nil backend "3" (user-login-name)
                                       "Title" "1" "")))))
    (unwind-protect
        (progn
          (with-temp-file backend
            (insert-file-contents source)
            (while (search-forward "/tmp" nil t)
              (replace-match tmp t t)))
          (with-temp-file (expand-file-name "date" tmp)
            (insert "#!/bin/sh\necho 20260101-000000\n"))
          (set-file-modes (expand-file-name "date" tmp) #o755)
          (with-temp-file victim (insert "precious"))
          (make-directory elsewhere)
          (make-directory spool)
          ;; Every name in the spool the backend has ever used.
          (make-symbolic-link victim (expand-file-name (concat ".tmp." name)
                                                       spool))
          (make-symbolic-link elsewhere (expand-file-name name spool))
          (should (equal 0 (funcall run)))
          (should (equal "precious" (with-temp-buffer
                                      (insert-file-contents victim)
                                      (buffer-string))))
          (should (directory-empty-p elsewhere))
          (let ((file (expand-file-name name spool)))
            (should-not (file-symlink-p file))
            (should (= #o600 (file-modes file)))
            (should (equal "%PDF new" (with-temp-buffer
                                        (insert-file-contents file)
                                        (buffer-string)))))
          (should-not (directory-files tmp nil "stage"))
          ;; The spool itself a symlink.
          (delete-directory spool t)
          (make-symbolic-link elsewhere spool)
          (should-not (equal 0 (funcall run)))
          (should (directory-empty-p elsewhere))
          ;; And no spool yet.
          (delete-file spool)
          (should (equal 0 (funcall run)))
          (should (= #o700 (file-modes spool)))
          (should (file-exists-p (expand-file-name name spool))))
      (delete-directory tmp t))))

(ert-deftest cmacs-print-handler-calls-the-name-cmacs-owns ()
  "The per-user handler asked `org.cmacs.Editor1', which is an interface."
  (let* ((handler (cmacs-print-tests--script "cmacs-print-handler"))
         (tmp (make-temp-file "cmacs-print-handler" t))
         (inbox (expand-file-name "mine/inbox" tmp))
         (process-environment
          (append (list (format "PATH=%s:%s" tmp (getenv "PATH"))
                        (concat "XDG_RUNTIME_DIR=" tmp)
                        (concat "HOME=" tmp)
                        (concat "CMACS_PRINT_TARGET_DIR=" tmp "/mine")
                        "IPP_JOB_ID=4" "IPP_JOB_NAME=Bill")
                  process-environment))
         (stub (lambda (name body)
                 (let ((file (expand-file-name name tmp)))
                   (with-temp-file file (insert "#!/bin/sh\n" body "\n"))
                   (set-file-modes file #o755))))
         (run (lambda ()
                (with-temp-buffer
                  (insert "%PDF x")
                  (should (equal 0 (call-process-region
                                    (point-min) (point-max) "sh" nil nil nil
                                    handler)))))))
    (unwind-protect
        (progn
          (funcall stub "notify-send" "exit 0")
          (funcall stub "gdbus"
                   "for a; do echo \"$a\"; done > \"$XDG_RUNTIME_DIR/asked\"")
          (funcall run)
          (with-temp-buffer
            (insert-file-contents (expand-file-name "asked" tmp))
            (should (re-search-forward "^--dest=org\\.cmacs\\.Editor$" nil t))
            (should (re-search-forward "^(cmacs-print-import-pdf " nil t)))
          (should-not (file-exists-p inbox))
          ;; Nobody home.
          (funcall stub "gdbus" "exit 1")
          (funcall run)
          (should (= 1 (length (directory-files inbox nil "\\.pdf\\'")))))
      (delete-directory tmp t))))

(provide 'cmacs-print-tests)
;;; cmacs-print-tests.el ends here
