;;; cmacs-rig-clawtilla-tests.el --- Point and Chat in a real session  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Point and Chat reads the screen through gowl's socket, and under
;; `cmacs --gowl' that socket is served by the very process that asks.
;; Whether that answers at all, or stops the desktop, only a session of
;; its own can say.
;;
;;   CMACS_RIG=1 src/emacs --batch -Q -L lisp/cmacs -L test/cmacs \
;;     --eval '(setq load-prefer-newer t)' -l ert \
;;     -l test/cmacs/cmacs-rig-clawtilla-tests.el -f ert-run-tests-batch-and-exit
;;
;; Without CMACS_RIG every test skips.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-rig
         (expand-file-name
          "cmacs-rig"
          (file-name-directory
           (or load-file-name
               (bound-and-true-p byte-compile-current-file)
               buffer-file-name))))

(defun cmacs-rig-clawtilla-tests--capture (rig identify)
  "Capture what is under the pointer in RIG; return (CAPTURE ERROR MAGIC).
With IDENTIFY no picture is asked for.  MAGIC is the picture's first
bytes, or nil when there is none."
  (cmacs-rig-do
   rig `(progn
          (require 'cmacs-clawtilla-point)
          (setq rig-point nil)
          (cmacs-clawtilla--point-capture
           ,identify
           (lambda (json err)
             (let* ((capture (and json (cmacs-clawtilla--parse json)))
                    (image (and (eq t (alist-get 'image capture))
                                (cmacs-clawtilla--point-image
                                 (alist-get 'id capture)))))
               (setq rig-point
                     (list capture err
                           (and image (append (substring image 1 4) nil)))))))
          t))
  (with-timeout (20 (error "The capture never answered"))
    (let (answer)
      (while (not (setq answer (cmacs-rig-eval
                                rig '(bound-and-true-p rig-point))))
        (accept-process-output nil 0.1))
      answer)))

(defun cmacs-rig-clawtilla-tests--geometry (rig field)
  "The layout geometry (X Y W H) of FIELD's window in RIG."
  (alist-get 'geometry (cmacs-rig-client rig (plist-get field :id))))

(ert-deftest cmacs-rig-test-clawtilla-point-reads-the-window-under-it ()
  "The window under the pointer is named and pictured, by its own compositor."
  (unless (equal (getenv "CMACS_RIG") "1")
    (ert-skip "rig tests run only with CMACS_RIG=1 (`just test-rig')"))
  (unless (fboundp 'cmacs-clawtilla--point-capture)
    (ert-skip "needs the clawtilla client"))
  (when-let* ((why (cmacs-rig-available-p)))
    (when (stringp why) (ert-skip (format "no rig here: %s" why))))
  (cmacs-rig-with-rig (rig)
    (let* ((field (cmacs-rig-spawn-field rig :title "rig point target"
                                         :app-id "rigpoint" :text "hello"))
           (g (cmacs-rig-clawtilla-tests--geometry rig field)))
      (cmacs-rig-eval rig `(progn (gowl-pointer-warp ,(+ (nth 0 g) 40)
                                                     ,(+ (nth 1 g) 40))
                                  t))
      (pcase-let ((`(,capture ,err ,magic)
                   (cmacs-rig-clawtilla-tests--capture rig nil)))
        (should-not err)
        (should (equal "rigpoint" (alist-get 'app capture)))
        (should (equal "rig point target" (alist-get 'title capture)))
        (should (equal (append "PNG" nil) magic)))
      ;; Something excluded on the screen: the window's name, no picture.
      (pcase-let ((`(,capture ,err ,magic)
                   (cmacs-rig-clawtilla-tests--capture rig t)))
        (should-not err)
        (should (equal "rigpoint" (alist-get 'app capture)))
        (should-not magic)))))

(provide 'cmacs-rig-clawtilla-tests)

;;; cmacs-rig-clawtilla-tests.el ends here
