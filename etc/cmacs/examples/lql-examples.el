;;; lql-examples.el --- Watches that see what is coming  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Copy what you want into your init file.  See
;; doc_org/cmacs/lql-dashboards.org.

;;; Code:

(require 'cmacs-lql)
(require 'cmacs-lql-watch)

;; A source of your own: how full the local file systems are.  Name only
;; local directories; asking a network one can wait on the network.
(defvar my-disks '("/" "/var/home" "/tmp"))

(cmacs-lql-define-source
 "disks" '(("mount" string) ("used_percent" double) ("free_gib" double))
 (lambda ()
   (delq nil
         (mapcar (lambda (dir)
                   (pcase (file-system-info dir)
                     (`(,total ,free ,_)
                      (list :mount dir
                            :used_percent (/ (round (* 1000.0 (- total free)) total) 10.0)
                            :free_gib (/ free 1073741824.0)))))
                 my-disks)))
 "How full the local file systems are."
 '(("mount" . plain)))

;; Full within two days.  Sampled every ten minutes, so it has enough to
;; go on after two hours.
(cmacs-lql-define-watch disk
  "fetch disks | fields mount, used_percent"
  :every 600
  :key "mount"
  :forecast '(:column "used_percent" :by "mount" :crosses 95 :within "2d")
  :bar '(:format "{spark:used_percent} {used_percent}% {eta:/}" :icon "󰋊"))

;; The plan runs out before it resets (a connected clawtilla).
(cmacs-lql-define-watch plan
  "fetch clawt_allowances | filter is_not_null(used_percent) | fields window, used_percent, resets"
  :every 300
  :key "window"
  :forecast '(:column "used_percent" :by "window" :crosses 100 :until "resets"))

;; Emacs is holding more buffers than it usually does.
(cmacs-lql-define-watch many-buffers
  "fetch buffers | summarize n = count()"
  :every 120
  :depends 'always
  :anomaly '(:column "n" :direction up))

(provide 'lql-examples)

;;; lql-examples.el ends here
