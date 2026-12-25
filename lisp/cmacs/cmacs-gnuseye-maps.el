;;; cmacs-gnuseye-maps.el --- GNU's Eye planet maps and appearance -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The images on the globe: Earth by day, its city lights and clouds, the
;; star sky, the Moon, the planets, the Sun and Saturn's rings.  They come
;; from Solar System Scope (https://www.solarsystemscope.com/textures/),
;; CC BY 4.0, are fetched once when a globe is first opened -- never when
;; a file is loaded -- and kept under ~/.cache/cmacs/gnuseye/textures as
;; NKk_NAME.jpg, N being `cmacs-gnuseye-texture-size' in thousands.
;;
;; Any older or smaller file there (the 2k PNGs of earlier versions) is
;; used until the wanted one has arrived.  Decoding, scaling and checking
;; are C, on worker threads; see cmacs-gnuseye-texture.c.
;;
;; The day map can be anything: `cmacs-gnuseye-base-texture' names an
;; equirectangular image, for instance NASA's Blue Marble.

;;; Code:

(require 'cl-lib)
(require 'format-spec)

(defvar cmacs-gnuseye-buffer)
(declare-function cmacs-gnuseye-fetch-map "cmacs-gnuseye-http.c")
(declare-function cmacs-gnuseye-set-map "cmacs-gnuseye-defuns.c")
(declare-function cmacs-gnuseye-set-appearance "cmacs-gnuseye-defuns.c")
(declare-function cmacs-gnuseye-globe-open-p "cmacs-gnuseye")
(declare-function cmacs-gnuseye--render-all "cmacs-gnuseye")
(defvar cmacs-gnuseye-base-texture)

(defconst cmacs-gnuseye-maps-credit
  "Planet and star maps: Solar System Scope (solarsystemscope.com), CC BY 4.0"
  "Who made the maps; shown in the legend and with each body.")

(defun cmacs-gnuseye-maps--set (symbol value)
  "Set SYMBOL to VALUE and, if a globe is open, show it."
  (set-default symbol value)
  (when (and (fboundp 'cmacs-gnuseye-globe-open-p)
             (cmacs-gnuseye-globe-open-p))
    (cmacs-gnuseye-maps-apply)))

(defcustom cmacs-gnuseye-texture-size 4096
  "Width of the planet and star maps kept on disk and on the GPU.
A map 4096 wide is about 45 MB of video memory with its mip levels; one
8192 wide is four times that, and there are up to thirteen.  Larger
files are scaled down when they are shown, and smaller ones are used
until one of this size has been fetched."
  :type '(choice (const 2048) (const 4096) (const 8192))
  :set #'cmacs-gnuseye-maps--set
  :initialize #'custom-initialize-default
  :group 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-celestial-texture-url
  "https://www.solarsystemscope.com/textures/download/%k_%s.%e"
  "URL of an equirectangular map.
%s is the map's name, %k the size of the file asked for (\"2k\", \"8k\")
and %e its extension.  A pattern with only %s works, for one size."
  :type 'string :group 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-night-legibility 0.34
  "Brightness of the globe's unlit side, from 0 (black) to 1.
It is what data on the night side is read against, so it does not go
with the rest of the realism."
  :type 'number :set #'cmacs-gnuseye-maps--set
  :initialize #'custom-initialize-default :group 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-city-lights 1.0
  "Strength of the city lights on the night side; 0 turns them off."
  :type 'number :set #'cmacs-gnuseye-maps--set
  :initialize #'custom-initialize-default :group 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-cloud-opacity 0.38
  "Opacity of the cloud layer, 0 (none) to 1.
It is a still picture, for looks.  While a radar or satellite cloud
layer shows it is off by itself: those are data."
  :type 'number :set #'cmacs-gnuseye-maps--set
  :initialize #'custom-initialize-default :group 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-atmosphere 1.0
  "Strength of the haze at the edge of the globe; 0 turns it off."
  :type 'number :set #'cmacs-gnuseye-maps--set
  :initialize #'custom-initialize-default :group 'cmacs-gnuseye)

(defcustom cmacs-gnuseye-star-brightness 1.5
  "Brightness of the star sky behind the globe; 0 turns it off.
The stars stand where they are over the Earth at the moment shown."
  :type 'number :set #'cmacs-gnuseye-maps--set
  :initialize #'custom-initialize-default :group 'cmacs-gnuseye)

(defconst cmacs-gnuseye-maps--table
  '(("earth_daymap" 8192 "jpg" day)
    ("earth_nightmap" 8192 "jpg" night)
    ("earth_clouds" 8192 "jpg" clouds)
    ("stars_milky_way" 8192 "jpg" sky)
    ("saturn_ring_alpha" 8192 "png" ring)
    ("sun" 8192 "jpg") ("moon" 8192 "jpg") ("mercury" 8192 "jpg")
    ("venus_atmosphere" 4096 "jpg") ("mars" 8192 "jpg")
    ("jupiter" 8192 "jpg") ("saturn" 8192 "jpg")
    ("uranus" 2048 "jpg") ("neptune" 2048 "jpg"))
  "(NAME LARGEST EXTENSION [GLOBE-MAP]) of every map.
LARGEST is the widest file there is; all exist at 2048 as well.")

(defun cmacs-gnuseye-maps-directory ()
  "Directory of the fetched maps."
  (expand-file-name "~/.cache/cmacs/gnuseye/textures/"))

(defun cmacs-gnuseye-maps--name (name size ext)
  "File of map NAME, SIZE texels wide, with extension EXT."
  (concat (cmacs-gnuseye-maps-directory)
          (format "%dk_%s.%s" (/ size 1024) name ext)))

(defun cmacs-gnuseye-maps--wanted (name)
  "Width map NAME should have on disk."
  (min cmacs-gnuseye-texture-size
       (or (nth 1 (assoc name cmacs-gnuseye-maps--table)) 2048)))

(defun cmacs-gnuseye-maps-file (name)
  "Best file there is for map NAME, or nil.
The wanted size, else a larger one, else a smaller one."
  (let* ((want (cmacs-gnuseye-maps--wanted name))
         (sizes (append (seq-filter (lambda (s) (>= s want))
                                    '(2048 4096 8192))
                        (seq-filter (lambda (s) (< s want))
                                    '(4096 2048)))))
    (cl-loop for size in sizes
             thereis (cl-loop for ext in '("jpg" "png")
                              for f = (cmacs-gnuseye-maps--name name size ext)
                              when (file-exists-p f) return f))))

(defun cmacs-gnuseye-maps--missing-p (name)
  "Non-nil when there is no file of map NAME as large as wanted."
  (let ((want (cmacs-gnuseye-maps--wanted name)))
    (not (cl-loop for size in '(2048 4096 8192)
                  thereis (and (>= size want)
                               (cl-loop for ext in '("jpg" "png")
                                        thereis (file-exists-p
                                                 (cmacs-gnuseye-maps--name
                                                  name size ext))))))))

(defun cmacs-gnuseye-maps-url (name)
  "URL to fetch map NAME from, at the smallest size that will do."
  (let* ((entry (assoc name cmacs-gnuseye-maps--table))
         (size (if (<= (cmacs-gnuseye-maps--wanted name) 2048)
                   2048 (nth 1 entry))))
    (format-spec cmacs-gnuseye-celestial-texture-url
                 `((?s . ,name) (?k . ,(format "%dk" (/ size 1024)))
                   (?e . ,(or (nth 2 entry) "jpg"))))))

(defun cmacs-gnuseye-maps-day-file ()
  "Image for the day side: `cmacs-gnuseye-base-texture' or the fetched one."
  (if (and cmacs-gnuseye-base-texture
           (file-exists-p cmacs-gnuseye-base-texture))
      (expand-file-name cmacs-gnuseye-base-texture)
    (cmacs-gnuseye-maps-file "earth_daymap")))

(defun cmacs-gnuseye-maps-appearance ()
  "The appearance options as a plist for `cmacs-gnuseye-set-appearance'."
  (list :night-floor cmacs-gnuseye-night-legibility
        :city-lights cmacs-gnuseye-city-lights
        :clouds cmacs-gnuseye-cloud-opacity
        :atmosphere cmacs-gnuseye-atmosphere
        :stars cmacs-gnuseye-star-brightness
        :max-texture cmacs-gnuseye-texture-size))

(defun cmacs-gnuseye-maps-apply (&optional buffer)
  "Show the maps there are, and the appearance options, on BUFFER's globe.
The images are decoded in the background.  Maps already shown are left
alone."
  (interactive)
  (let ((buffer (or buffer cmacs-gnuseye-buffer)))
    (when (and (buffer-live-p buffer) (fboundp 'cmacs-gnuseye-set-map))
      (cmacs-gnuseye-set-appearance buffer (cmacs-gnuseye-maps-appearance))
      (dolist (entry cmacs-gnuseye-maps--table)
        (let ((map (nth 3 entry))
              file)
          (when map
            (setq file (if (eq map 'day)
                           (cmacs-gnuseye-maps-day-file)
                         (cmacs-gnuseye-maps-file (car entry))))
            (when file
              (ignore-errors (cmacs-gnuseye-set-map buffer map file)))))))))

(defvar cmacs-gnuseye-maps--fetching nil
  "Names of the maps still to be fetched, or nil.")
(defvar cmacs-gnuseye-maps--failed nil
  "Names of the maps that could not be fetched in this session.")

(defun cmacs-gnuseye-maps--arrived (name)
  "Show map NAME, which is on disk now."
  (when (cmacs-gnuseye-globe-open-p)
    (if (nth 3 (assoc name cmacs-gnuseye-maps--table))
        (cmacs-gnuseye-maps-apply)
      ;; A body takes its better map up at the next render.
      (cmacs-gnuseye--render-all))))

(defun cmacs-gnuseye-maps--fetch-next ()
  "Fetch the first map of the queue, then the rest."
  (let ((name (car cmacs-gnuseye-maps--fetching)))
    (if (not (and name (cmacs-gnuseye-globe-open-p)))
        (progn
          (when (and (not name) (not cmacs-gnuseye-maps--failed))
            (message "GNU's Eye: maps ready"))
          (setq cmacs-gnuseye-maps--fetching nil))
      (cmacs-gnuseye-fetch-map
       (cmacs-gnuseye-maps-url name)
       (cmacs-gnuseye-maps--name name (cmacs-gnuseye-maps--wanted name)
                                 (nth 2 (assoc name cmacs-gnuseye-maps--table)))
       (cmacs-gnuseye-maps--wanted name)
       (lambda (ok err)
         (unless ok
           (push name cmacs-gnuseye-maps--failed)
           (message "GNU's Eye: no map %s: %s" name err))
         (pop cmacs-gnuseye-maps--fetching)
         (unwind-protect
             (when ok (cmacs-gnuseye-maps--arrived name))
           (cmacs-gnuseye-maps--fetch-next)))))))

(defun cmacs-gnuseye-maps-fetch (&optional names)
  "Fetch the maps that are missing at `cmacs-gnuseye-texture-size'.
NAMES limits it to those.  One after the other, in the background; each
is shown as it arrives.  Does nothing unless a globe is open.
Interactively, ones that failed before are tried again."
  (interactive)
  (when (called-interactively-p 'any)
    (setq cmacs-gnuseye-maps--failed nil))
  (when (and (fboundp 'cmacs-gnuseye-fetch-map)
             (cmacs-gnuseye-globe-open-p)
             (not cmacs-gnuseye-maps--fetching))
    (let ((missing
           (seq-filter
            (lambda (name)
              (and (cmacs-gnuseye-maps--missing-p name)
                   (not (member name cmacs-gnuseye-maps--failed))))
            (or names (mapcar #'car cmacs-gnuseye-maps--table)))))
      (when missing
        (make-directory (cmacs-gnuseye-maps-directory) t)
        (message "GNU's Eye: fetching %d maps in the background.  %s"
                 (length missing) cmacs-gnuseye-maps-credit)
        (setq cmacs-gnuseye-maps--fetching missing)
        (cmacs-gnuseye-maps--fetch-next)))))

(provide 'cmacs-gnuseye-maps)
;;; cmacs-gnuseye-maps.el ends here
