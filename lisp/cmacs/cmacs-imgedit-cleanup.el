;;; cmacs-imgedit-cleanup.el --- Turn generated pictures into assets  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; An image generator asked for pixel art gives a large picture that only
;; looks like it: each "pixel" is about ten real ones, blurred, a little
;; off the grid, in thousands of colours.  `cmacs-imgedit-clean-up-file'
;; finds the grid and writes the sprite at its true size, one pixel per
;; art pixel, with a small palette and a transparent background.
;;
;;   pixel   enlarged pixel art to its true resolution
;;   sprite  background off, specks dropped, cropped, hard edges
;;   tile    made to repeat without a seam
;;
;; The result is always a new file beside the original, NAME-clean.png or
;; NAME-clean-2.png and so on.  Nothing here writes over a file.  The work
;; happens on another thread (cmacs/imgedit/cmacs-imgedit-cleanup.c).

;;; Code:

(require 'cl-lib)

(declare-function cmacs-imgedit--clean-picture "cmacs-imgedit-defuns.c"
                  (input output kind colors steps grid scale callback))
(declare-function cmacs-imgedit--check-asset "cmacs-imgedit-defuns.c"
                  (path callback))
(declare-function cmacs-imgedit-open-file "cmacs-imgedit" (file))
(defvar cmacs-imgedit--path)

(defcustom cmacs-imgedit-cleanup-colors 32
  "Most colours a cleaned-up piece of pixel art keeps; 0 keeps all.
Fewer are used when the rest would only be shades of the same colours."
  :type '(integer :match (lambda (_ v) (and (integerp v) (<= 0 v 256))))
  :group 'cmacs-imgedit)

(defcustom cmacs-imgedit-cleanup-steps '(background alpha orphans)
  "What cleaning up pixel art does besides finding its grid and colours.
`background' makes the ground colour transparent, `alpha' makes every
pixel fully there or not at all, `orphans' removes lone pixels close to
their surroundings and `jaggies' the spare corners of stepped lines --
off by default, because it also takes corners that were drawn on
purpose."
  :type '(set (const background) (const alpha) (const orphans)
              (const jaggies))
  :group 'cmacs-imgedit)

(defconst cmacs-imgedit-cleanup-kinds '(pixel sprite tile)
  "The kinds of clean-up.")

(defun cmacs-imgedit-cleanup-name (file)
  "A free name for the cleaned-up version of FILE, in the same directory."
  (let* ((base (concat (file-name-sans-extension (expand-file-name file))
                       "-clean"))
         (name (concat base ".png"))
         (n 2))
    (while (file-exists-p name)
      (setq name (format "%s-%d.png" base n)
            n (1+ n)))
    name))

(defun cmacs-imgedit-cleanup-report (answer)
  "Describe the plist ANSWER of a finished clean-up in one line."
  (format "%s: %dx%d -> %dx%d, %d colours%s"
          (abbreviate-file-name (plist-get answer :file))
          (plist-get answer :source-width) (plist-get answer :source-height)
          (plist-get answer :width) (plist-get answer :height)
          (plist-get answer :colors)
          (pcase (plist-get answer :kind)
            ('pixel (format ", art pixel %.4g (confidence %d%%)"
                            (plist-get answer :grid)
                            (round (* 100 (plist-get answer :confidence)))))
            (_ ""))))

(cl-defun cmacs-imgedit-clean-up (file callback &key (kind 'pixel) out colors
                                       (steps nil steps-given) grid scale)
  "Clean up the picture FILE and call CALLBACK with a plist about it.
KIND is one of `cmacs-imgedit-cleanup-kinds'.  The result goes to OUT, or
beside FILE under a new name; a file that exists is never written over.
COLORS and STEPS default to `cmacs-imgedit-cleanup-colors' and
`cmacs-imgedit-cleanup-steps'.  GRID is the edge of an art pixel, nil to
find it.  SCALE enlarges the result by a whole factor.

The plist has :file, :kind, :width, :height, :source-width,
:source-height, :grid, :confidence and :colors, or :error alone.  A
picture whose pixel grid is not found is an error and leaves no file.
Returns the name the result will have."
  (unless (fboundp 'cmacs-imgedit--clean-picture)
    (user-error "This cmacs was built without imgedit"))
  (unless (memq kind cmacs-imgedit-cleanup-kinds)
    (user-error "Unknown clean-up: %s" kind))
  (setq file (expand-file-name file))
  (when (file-remote-p file)
    (user-error "Copy the picture to this machine first"))
  (unless (file-readable-p file)
    (user-error "Cannot read %s" file))
  (let* ((out (if out (expand-file-name out)
                (cmacs-imgedit-cleanup-name file)))
         ;; Written whole or not at all: the worker fills a file of its
         ;; own, and `rename-file' refuses a name that was taken since.
         (tmp (make-temp-file (expand-file-name
                               ".cmacs-clean-" (file-name-directory out))
                              nil ".png")))
    (when (file-exists-p out)
      (delete-file tmp)
      (user-error "%s exists" out))
    (condition-case err
        (cmacs-imgedit--clean-picture
         file tmp kind (or colors cmacs-imgedit-cleanup-colors)
         (if steps-given steps cmacs-imgedit-cleanup-steps)
         grid (or scale 1)
         (lambda (answer)
           (let ((error (plist-get answer :error)))
             (unless error
               (condition-case err
                   (progn
                     (set-file-modes tmp (logand #o666 (default-file-modes)))
                     (rename-file tmp out nil))
                 (error (setq error (error-message-string err)))))
             (when (file-exists-p tmp) (delete-file tmp))
             (funcall callback
                      (if error (list :error error)
                        (append (list :file out :kind kind) answer))))))
      (error (when (file-exists-p tmp) (delete-file tmp))
             (signal (car err) (cdr err))))
    out))

;;;###autoload
(defun cmacs-imgedit-clean-up-file (file &optional kind grid)
  "Clean up the generated picture FILE into a new file beside it.
KIND is `pixel' (the default): fake pixel art becomes a sprite at its
true resolution; `sprite': the background goes and the rest is cropped;
or `tile': it repeats without a seam.  GRID is the size of an art pixel
when it is known.  Interactively a prefix argument asks for both.  The
original is only read."
  (interactive
   (let ((file (read-file-name
                "Clean up picture: " nil
                (or (bound-and-true-p cmacs-imgedit--path)
                    (and buffer-file-name
                         (string-match-p "\\.\\(png\\|jpe?g\\|bmp\\|gif\\)\\'"
                                         buffer-file-name)
                         buffer-file-name))
                t)))
     (if current-prefix-arg
         (let ((kind (intern (completing-read
                              "Kind: " cmacs-imgedit-cleanup-kinds nil t nil
                              nil "pixel"))))
           (list file kind
                 (and (eq kind 'pixel)
                      (let ((n (read-number "Size of an art pixel (0 = find it): "
                                            0)))
                        (and (> n 0) n)))))
       (list file))))
  (let ((out (cmacs-imgedit-clean-up
              file
              (lambda (answer)
                (if (plist-get answer :error)
                    (message "Clean-up failed: %s" (plist-get answer :error))
                  (message "%s" (cmacs-imgedit-cleanup-report answer))))
              :kind (or kind 'pixel) :grid grid)))
    (message "Cleaning up into %s..." (file-name-nondirectory out))))

(defun cmacs-imgedit-check-asset (file callback)
  "Check the downloaded picture or GLB model FILE on another thread.
CALLBACK is called with nil when it can be used, else with a sentence
saying what is wrong with it.  FILE is never changed.  Return nil without
calling CALLBACK when there is no check for this kind of file."
  (when (and (fboundp 'cmacs-imgedit--check-asset)
             (string-match-p "\\.\\(png\\|jpe?g\\|glb\\)\\'" (downcase file)))
    (cmacs-imgedit--check-asset
     file (lambda (answer) (funcall callback (plist-get answer :error))))
    t))

(provide 'cmacs-imgedit-cleanup)

;;; cmacs-imgedit-cleanup.el ends here
