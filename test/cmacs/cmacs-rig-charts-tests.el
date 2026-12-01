;;; cmacs-rig-charts-tests.el --- Charts and media jobs over the wire  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; What the unit tests cannot show: a picture arriving over a real MCP
;; socket and a drawing over the real bus, redacted by the child's own
;; rules; a paid media job asked for over MCP staying where it is, and
;; everything short of a person failing to move it; a chart on a real
;; frame, hovered and clicked.
;;
;;   CMACS_RIG=1 src/emacs --batch -Q -L lisp/cmacs -L test/cmacs \
;;     --eval '(setq load-prefer-newer t)' -l ert \
;;     -l test/cmacs/cmacs-rig-charts-tests.el -f ert-run-tests-batch-and-exit
;;
;; Without CMACS_RIG every test skips.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)
(require 'cmacs)
(require 'cmacs-rig
         (expand-file-name
          "cmacs-rig"
          (file-name-directory
           (or load-file-name
               (bound-and-true-p byte-compile-current-file)
               buffer-file-name))))

(defvar cmacs-rig-charts-tests--rig nil "The rig this file's tests share.")

(defconst cmacs-rig-charts-tests--secret "rigchartsecretqx")

(defun cmacs-rig-charts-tests--rig ()
  "The shared rig, started on first use; skips when there is none."
  (unless (equal (getenv "CMACS_RIG") "1")
    (ert-skip "rig tests run only with CMACS_RIG=1 (`just test-rig')"))
  (when-let* ((why (cmacs-rig-available-p)))
    (when (stringp why) (ert-skip (format "no rig here: %s" why))))
  (unless (and cmacs-rig-charts-tests--rig
               (cmacs-rig-alive-p cmacs-rig-charts-tests--rig))
    (setq cmacs-rig-charts-tests--rig
          (cmacs-rig-start
           :files `(("home/.config/cmacs/journal-filters.yaml"
                     . ,(format "filters:\n  - match: {buffer: '%s'}\n    exclude: true\n"
                                cmacs-rig-charts-tests--secret)))
           :init '((setq cmacs-ai-media-urls '((meshy . "http://127.0.0.1:9")))))))
  cmacs-rig-charts-tests--rig)

(add-hook 'kill-emacs-hook
          (lambda ()
            (when cmacs-rig-charts-tests--rig
              (ignore-errors (cmacs-rig-stop cmacs-rig-charts-tests--rig)))))

(defconst cmacs-rig-charts-tests--query
  "data {t: 1, v: 2}, {t: 2, v: 5}, {t: 3, v: 4} | chart line, x: t, y: v")

(ert-deftest cmacs-rig-charts-test-mcp-picture ()
  "lql_chart answers with a PNG."
  (let* ((rig (cmacs-rig-charts-tests--rig))
         (result (cmacs-rig-call rig "lql_chart"
                                 (list :query cmacs-rig-charts-tests--query
                                       :theme "nord" :width 300 :height 200)
                                 60))
         (image (cl-find "image" (append (alist-get 'content result) nil)
                         :key (lambda (c) (alist-get 'type c)) :test #'equal)))
    (should-not (alist-get 'isError result))
    (should (string-search "line chart of 3 rows" (cmacs-rig-result-text result)))
    (should (equal "image/png" (alist-get 'mimeType image)))
    (let ((bytes (base64-decode-string (alist-get 'data image))))
      (should (equal "PNG" (substring bytes 1 4)))
      ;; The size asked for, as the header says it.
      (should (= 300 (+ (* 256 (aref bytes 18)) (aref bytes 19)))))
    ;; A bad query is an answer, and leaves no file behind.
    (let ((bad (cmacs-rig-call rig "lql_chart" (list :query "fetch nosuch"))))
      (should (alist-get 'isError bad))
      (should (string-search "nosuch" (cmacs-rig-result-text bad))))
    (should-not (directory-files (cmacs-rig-runtime rig) nil "cmacs-lql-chart"))))

(ert-deftest cmacs-rig-charts-test-dbus-drawing ()
  "Lql.Chart draws as text and as SVG over the bus."
  (skip-unless (executable-find "gdbus"))
  (let* ((rig (cmacs-rig-charts-tests--rig))
         (call (lambda (&rest args)
                 (cdr (apply #'cmacs-rig-dbus rig "call" "--dest"
                             (format "org.cmacs.Editor.Pid%d" (cmacs-rig-pid rig))
                             "--object-path" "/org/cmacs/Editor"
                             "--method" "org.cmacs.Editor1.Lql.Chart" args)))))
    (should (string-search "<svg" (funcall call cmacs-rig-charts-tests--query
                                           "svg" "nord" "300" "200")))
    (should (string-search "└" (decode-coding-string
                                (encode-coding-string
                                 (funcall call cmacs-rig-charts-tests--query "text" "" "0" "0")
                                 'utf-8 t)
                                'utf-8)))
    (should (string-search "error: " (funcall call "fetch nosuch" "text" "" "0" "0")))))

(ert-deftest cmacs-rig-charts-test-redacted ()
  "A chart of buffers draws no excluded buffer, through either door."
  (skip-unless (executable-find "gdbus"))
  (let* ((rig (cmacs-rig-charts-tests--rig))
         (q "fetch buffers | chart hbar, x: name, y: size"))
    (cmacs-rig-do rig `(progn (get-buffer-create ,(concat "x-" cmacs-rig-charts-tests--secret))
                              (get-buffer-create "rigchartpublicqx") t))
    (let ((svg (cdr (cmacs-rig-dbus
                     rig "call" "--dest" (format "org.cmacs.Editor.Pid%d" (cmacs-rig-pid rig))
                     "--object-path" "/org/cmacs/Editor"
                     "--method" "org.cmacs.Editor1.Lql.Chart" q "svg" "nord" "0" "0"))))
      (should (string-search "rigchartpublicqx" svg))
      (should-not (string-search cmacs-rig-charts-tests--secret svg)))
    (let ((text (cmacs-rig-tool-text rig "lql_query" (list :query q :chart t))))
      (should-not (string-search cmacs-rig-charts-tests--secret text)))))

(ert-deftest cmacs-rig-charts-test-media-stays-pending ()
  "A paid job asked for over MCP waits, and nothing but a person moves it."
  (let ((rig (cmacs-rig-charts-tests--rig)))
    (cmacs-rig-do rig '(progn (require 'cmacs-ai-media)
                              (setq cmacs-brigade-auto-approve t)
                              (defalias 'cmacs-ai-media--secret
                                (lambda (_) (cons "id" "made-up")))
                              t))
    (let* ((text (cmacs-rig-tool-text rig "media_submit"
                                      (list :service "meshy" :model "text-to-3d"
                                            :prompt "a chair")))
           (id (and (string-match "Job \\(m[0-9-]+\\)" text) (match-string 1 text))))
      (should id)
      (should (string-search "waiting" text))
      (dolist (attempt (list `(cmacs-ai-media-approve ,id)
                             `(call-interactively 'cmacs-ai-media-approve)
                             `(let ((this-command 'cmacs-ai-media-approve))
                                (cmacs-ai-media-approve ,id))))
        (should-error (cmacs-rig-eval rig attempt)))
      (ignore-errors (cmacs-rig-tool-text rig "execute_command"
                                          (list :command "cmacs-ai-media-approve")))
      (should (equal "pending"
                     (cmacs-rig-eval rig `(symbol-name (cmacs-ai-media-job-state
                                                        (cmacs-ai-media-get ,id))))))
      (should (string-search "pending" (cmacs-rig-tool-text rig "media_status" (list :id id))))
      (cmacs-rig-tool-text rig "media_cancel" (list :id id))
      (should (equal "refused"
                     (cmacs-rig-eval rig `(symbol-name (cmacs-ai-media-job-state
                                                        (cmacs-ai-media-get ,id)))))))))

(ert-deftest cmacs-rig-charts-test-picture-on-a-frame ()
  "On a real frame a chart is an image with hot spots, and a click finds its row."
  (let ((rig (cmacs-rig-charts-tests--rig)))
    (cmacs-rig-do rig `(progn (require 'cmacs-lql-results)
                              (cmacs-lql-query ,cmacs-rig-charts-tests--query) t))
    (cmacs-rig-wait-for
     rig '(cl-some (lambda (b) (and (eq 'cmacs-lql-chart-mode
                                        (buffer-local-value 'major-mode b))
                                    (> (buffer-size b) 0)))
                   (buffer-list))
     20)
    (should
     (equal '(svg 3 2)
            (cmacs-rig-eval
             rig
             '(with-current-buffer
                  (cl-find-if (lambda (b) (eq 'cmacs-lql-chart-mode
                                              (buffer-local-value 'major-mode b)))
                              (buffer-list))
                (let* ((image (get-text-property (point-min) 'display))
                       (map (plist-get (cdr image) :map))
                       (hits (plist-get (cdr image) :lql-hits))
                       (last (aref hits (1- (length hits)))))
                  (list (plist-get (cdr image) :type) (length map)
                        (aref (cmacs-lql-chart--hit-at hits (aref last 1) (aref last 2))
                              5)))))))))

(provide 'cmacs-rig-charts-tests)

;;; cmacs-rig-charts-tests.el ends here
