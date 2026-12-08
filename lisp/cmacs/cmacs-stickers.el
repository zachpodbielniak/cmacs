;;; cmacs-stickers.el --- Sticker library manager and insertion -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The sticker library is gowl's (deps/gowl/src/stickers): a folder,
;; $GOWL_STICKER_DIR or ~/.local/share/gowl/stickers, of COLLECTIONS,
;; each holding PACKS that are libresticker `pack.json' folders -- the
;; Android keyboard's own format, so packs move between the two as they
;; are.  Every zip you import becomes its own collection; stickers you
;; make yourself go in `mine'.
;;
;; This file is the Emacs side of it:
;;
;;   M-x cmacs-stickers         the manager: collections and packs as
;;                              collapsible sections, each pack a grid
;;                              of thumbnails.  Import zips (a file or a
;;                              URL), export to libresticker or Matrix,
;;                              make packs, add images, tag, rename,
;;                              move, favourite, remove (to the trash).
;;   M-x cmacs-stickers-pick    pick one by name and insert it here.
;;   cmacs-stickers-insert      put one into a buffer: an Org link
;;                              (inline image) in Org, an image elsewhere.
;;
;; Reading and authoring go through the `cmacs-stickers-*' DEFUNs (C,
;; cmacs/stickers).  Importing and exporting zips runs the `gowl-sticker'
;; program asynchronously: zips need libarchive, which Emacs does not
;; link, and an import of a large pack must never block the editor --
;; under `cmacs --gowl' that thread is also the desktop's.
;;
;; Pasting into OTHER windows is the gowl `stickers' module's, from the
;; Super+space menu; its rules are `cmacs-gowl-stickers-*'
;; (cmacs-gowl-stickers.el).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-evil)

(declare-function cmacs-stickers-directory "cmacs-stickers-defuns.c" ())
(declare-function cmacs-stickers-refresh "cmacs-stickers-defuns.c" (&optional force))
(declare-function cmacs-stickers-generation "cmacs-stickers-defuns.c" ())
(declare-function cmacs-stickers-collections "cmacs-stickers-defuns.c" ())
(declare-function cmacs-stickers-pack-stickers "cmacs-stickers-defuns.c" (collection pack))
(declare-function cmacs-stickers-search "cmacs-stickers-defuns.c" (query &optional limit))
(declare-function cmacs-stickers-get "cmacs-stickers-defuns.c" (id))
(declare-function cmacs-stickers-note-used "cmacs-stickers-defuns.c" (id))
(declare-function cmacs-stickers-problems "cmacs-stickers-defuns.c" ())
(declare-function cmacs-stickers-create-collection "cmacs-stickers-defuns.c"
                  (name &optional description))
(declare-function cmacs-stickers-create-pack "cmacs-stickers-defuns.c"
                  (collection name &optional author))
(declare-function cmacs-stickers-add-file "cmacs-stickers-defuns.c"
                  (collection pack file &optional name tags no-scale))
(declare-function cmacs-stickers-update "cmacs-stickers-defuns.c" (id &rest props))
(declare-function cmacs-stickers-set-favorite "cmacs-stickers-defuns.c" (id flag))
(declare-function cmacs-stickers-move "cmacs-stickers-defuns.c"
                  (id &optional collection pack position))
(declare-function cmacs-stickers-move-pack "cmacs-stickers-defuns.c"
                  (collection pack dest))
(declare-function cmacs-stickers-rename "cmacs-stickers-defuns.c"
                  (target name &optional extra))
(declare-function cmacs-stickers-remove "cmacs-stickers-defuns.c" (target))
(declare-function org-display-inline-images "org" (&optional include-linked refresh beg end))
(declare-function dired-get-marked-files "dired"
                  (&optional localp arg filter distinguish-one-marked error))
(declare-function url-path-and-query "url-util" (urlobj))
(declare-function gowl-running-p "cmacs-gowl.c" ())
(declare-function gowl-run-command "cmacs-gowl.c" (line))

(defgroup cmacs-stickers nil
  "The sticker library: libresticker packs, collections, insertion."
  :group 'cmacs
  :prefix "cmacs-stickers-")

(defcustom cmacs-stickers-thumbnail-size 96
  "Height and width, in pixels, of a sticker in the manager's grid."
  :type 'integer)

(defcustom cmacs-stickers-insert-size 160
  "Largest side, in pixels, of a sticker inserted as an image."
  :type 'integer)

(defcustom cmacs-stickers-insert-style 'auto
  "How `cmacs-stickers-insert' puts a sticker into a buffer.
`link'  an Org file link, shown inline in Org buffers;
`image' the image itself (a display property on a placeholder);
`auto'  `link' in Org mode, `image' everywhere else."
  :type '(choice (const :tag "Org link in Org, image elsewhere" auto)
                 (const :tag "Org link" link)
                 (const :tag "Image" image)))

(defcustom cmacs-stickers-program nil
  "The `gowl-sticker' program, or nil to find it.
Found next to this Emacs first (the tree's deps/gowl build, so a
development build uses the matching one), then on `exec-path'."
  :type '(choice (const :tag "Find it" nil) file))

(defcustom cmacs-stickers-download-directory
  (expand-file-name "cmacs-stickers" temporary-file-directory)
  "Where `cmacs-stickers-import' puts a zip it downloads before importing."
  :type 'directory)

(defcustom cmacs-stickers-moods
  '("happy" "laughing" "smug" "angry" "sad" "surprised" "love" "tired"
    "confused" "cool" "calm")
  "The moods offered when tagging: libresticker's own list."
  :type '(repeat string))

(defcustom cmacs-stickers-paste-delay 2
  "Seconds `cmacs-stickers-paste-at-point' waits for you to change focus."
  :type 'number)

(defcustom cmacs-stickers-imported-functions nil
  "Called with the import result plist after a zip is imported.
The plist holds :file :collection :kind :packs :stickers :duplicates."
  :type 'hook)

(defface cmacs-stickers-collection '((t :inherit outline-1 :height 1.15))
  "A collection heading in the manager.")

(defface cmacs-stickers-pack '((t :inherit outline-2))
  "A pack heading in the manager.")

(defface cmacs-stickers-dim '((t :inherit shadow))
  "Counts, sources and hints in the manager.")

(defface cmacs-stickers-selected '((t :box (:line-width 3 :color "#f5c211")))
  "The sticker at point in the manager's grid.")

;;;; The program

(defun cmacs-stickers--program ()
  "The `gowl-sticker' executable, or signal a `user-error'."
  (or (and cmacs-stickers-program (file-executable-p cmacs-stickers-program)
           cmacs-stickers-program)
      (cl-loop for type in '("debug" "release")
               for f = (expand-file-name
                        (format "../deps/gowl/build/%s/gowl-sticker" type)
                        invocation-directory)
               when (file-executable-p f) return f)
      (executable-find "gowl-sticker")
      (user-error "No `gowl-sticker' program: build deps/gowl with libarchive-devel installed")))

(defun cmacs-stickers--run (args on-done)
  "Run `gowl-sticker --json ARGS' asynchronously.
ON-DONE is called with the parsed JSON (lists and plists) on success,
or with (:error MESSAGE) on failure.  Returns the process."
  (let* ((out (generate-new-buffer " *gowl-sticker*"))
         (err (generate-new-buffer " *gowl-sticker-err*")))
    (make-process
     :name "gowl-sticker"
     :buffer out
     :stderr err
     :noquery t
     :connection-type 'pipe
     :command (append (list (cmacs-stickers--program) "--json") args)
     :sentinel
     (lambda (proc _event)
       (unless (process-live-p proc)
         (unwind-protect
             (let ((ok (zerop (process-exit-status proc)))
                   (text (with-current-buffer out (buffer-string)))
                   (msg (with-current-buffer err
                          (string-trim (buffer-string)))))
               (funcall on-done
                        (if ok
                            (condition-case nil
                                (json-parse-string
                                 text :object-type 'plist :array-type 'list
                                 :null-object nil :false-object nil)
                              (error nil))
                          (list :error (if (string-empty-p msg)
                                           "gowl-sticker failed"
                                         msg)))))
           (kill-buffer out)
           (kill-buffer err)))))))

;;;; Inserting

(declare-function cmacs-stickers-thumbnail "cmacs-stickers-defuns.c" (id &optional size))

(defun cmacs-stickers--image (path size &optional id)
  "An image spec for PATH no larger than SIZE pixels a side.
When this Emacs cannot decode PATH's format itself (a build without
GIF or WebP support), the store's PNG thumbnail of sticker ID stands
in -- libgowl decodes every format a pack may carry.  Nil when neither
works."
  (or (and (image-supported-file-p path)
           (ignore-errors
             (create-image path nil nil :max-width size :max-height size
                           :ascent 'center)))
      (and id
           (let ((thumb (ignore-errors (cmacs-stickers-thumbnail id size))))
             (and thumb
                  (create-image thumb 'png nil :max-width size :max-height size
                                :ascent 'center))))))

;;;###autoload
(defun cmacs-stickers-insert (id &optional buffer)
  "Insert sticker ID at point in BUFFER (the current buffer by default).
In Org (with `cmacs-stickers-insert-style' `auto' or `link') it is a
file link shown inline; elsewhere the image itself, standing on the
text \"[sticker: NAME]\" so the buffer's text stays meaningful.  A
read-only buffer gets nothing: the file's path goes to the kill ring."
  (interactive (list (cmacs-stickers--read-sticker "Insert sticker: ")))
  (let ((s (or (cmacs-stickers-get id) (user-error "No sticker `%s'" id))))
    (with-current-buffer (or buffer (current-buffer))
      (if buffer-read-only
          (progn (kill-new (plist-get s :path))
                 (message "Buffer is read-only: sticker path copied"))
        (let ((style (if (eq cmacs-stickers-insert-style 'auto)
                         (if (derived-mode-p 'org-mode) 'link 'image)
                       cmacs-stickers-insert-style)))
          (if (eq style 'link)
              (progn
                (insert (format "[[file:%s]]" (plist-get s :path)))
                (when (and (derived-mode-p 'org-mode)
                           (fboundp 'org-display-inline-images))
                  (org-display-inline-images nil t (line-beginning-position)
                                             (line-end-position))))
            (let ((img (cmacs-stickers--image (plist-get s :path)
                                              cmacs-stickers-insert-size id)))
              (if img
                  (insert-image img (format "[sticker: %s]" (plist-get s :name)))
                (insert (format "[[file:%s]]" (plist-get s :path)))))))
        (cmacs-stickers-note-used id)))))

(defun cmacs-stickers--candidates (&optional query)
  "Stickers matching QUERY as (DISPLAY . ID) pairs, best first."
  (mapcar (lambda (s)
            (cons (format "%s  %s / %s%s"
                          (plist-get s :name)
                          (plist-get s :collection-name)
                          (plist-get s :pack-name)
                          (if (plist-get s :tags)
                              (concat "  [" (string-join (plist-get s :tags) ", ") "]")
                            ""))
                  (plist-get s :id)))
          (cmacs-stickers-search (or query "") 500)))

(defun cmacs-stickers--read-sticker (prompt)
  "Read a sticker with completion and PROMPT; return its id."
  (let* ((cands (or (cmacs-stickers--candidates)
                    (user-error "The sticker library is empty: M-x cmacs-stickers to import a pack")))
         (pick (completing-read prompt cands nil t)))
    (or (cdr (assoc pick cands)) (user-error "No sticker chosen"))))

;;;###autoload
(defun cmacs-stickers-pick ()
  "Choose a sticker by name, tag, pack or collection and insert it here."
  (interactive)
  (cmacs-stickers-insert (cmacs-stickers--read-sticker "Sticker: ")))

;;;; Importing and exporting

;;;###autoload
(defun cmacs-stickers-import (source &optional name)
  "Import SOURCE, a sticker zip file or an http(s) URL of one.
It becomes a new collection, named after the zip unless NAME is given.
libresticker's three shapes are read: a pack (`pack.json'), the app's
export (`libresticker-stickers.json'), and the release page's
`*-matrix.zip' Matrix packs.  A URL is downloaded first, into
`cmacs-stickers-download-directory'.  Everything runs in the
background; the manager refreshes when it is done."
  (interactive
   (let ((src (read-string "Import sticker zip (file or URL): " nil nil
                           (thing-at-point 'url))))
     (list (if (string-match-p "\\`https?://" src) src (expand-file-name src))
           (when current-prefix-arg (read-string "Collection name: ")))))
  (if (string-match-p "\\`https?://" source)
      (cmacs-stickers--download source
                                (lambda (file) (cmacs-stickers-import file name)))
    (unless (file-readable-p source)
      (user-error "No such file: %s" source))
    (message "Importing %s..." (file-name-nondirectory source))
    (cmacs-stickers--run
     (append (list "import") (when name (list "--name" name)) (list source))
     (lambda (result)
       (if (plist-get result :error)
           (message "Sticker import failed: %s" (plist-get result :error))
         (dolist (r result)
           (message "Imported %d sticker(s) in %d pack(s) as `%s'"
                    (plist-get r :stickers) (plist-get r :packs)
                    (plist-get r :collection))
           (run-hook-with-args 'cmacs-stickers-imported-functions r))
         (cmacs-stickers-refresh t)
         (cmacs-stickers--redisplay-all))))))

(defun cmacs-stickers--download (url then)
  "Download URL into `cmacs-stickers-download-directory', then call THEN.
Asynchronous; THEN gets the file name."
  (require 'url)
  (let* ((dir (file-name-as-directory cmacs-stickers-download-directory))
         (name (file-name-nondirectory (car (url-path-and-query
                                             (url-generic-parse-url url)))))
         (file (expand-file-name (if (string-empty-p name) "stickers.zip" name) dir)))
    (make-directory dir t)
    (message "Downloading %s..." url)
    (url-retrieve
     url
     (lambda (status)
       (let ((buf (current-buffer)))
         (unwind-protect
             (if (plist-get status :error)
                 (message "Download failed: %S" (plist-get status :error))
               (goto-char (point-min))
               (re-search-forward "\r?\n\r?\n" nil 'move)
               (let ((coding-system-for-write 'binary))
                 (write-region (point) (point-max) file nil 'silent))
               (funcall then file))
           (kill-buffer buf))))
     nil t)))

;;;###autoload
(defun cmacs-stickers-export (targets format file)
  "Export TARGETS (pack or collection ids, or \"all\") as FORMAT to FILE.
FORMAT is `pack' (a libresticker pack zip: one pack), `export' (the
app's backup zip: any number of packs, which the Android app imports
all at once) or `matrix' (an MSC2545 image pack for FluffyChat, Cinny
or Nheko: one pack)."
  (interactive
   (let* ((target (or (cmacs-stickers--target-at-point)
                      (read-string "Export (COLLECTION, COLLECTION/PACK or all): ")))
          (fmt (intern (completing-read "Format: " '("pack" "export" "matrix")
                                        nil t nil nil
                                        (if (string-search "/" target) "pack" "export"))))
          (default (format "%s%s.zip"
                           (replace-regexp-in-string "/" "-" target)
                           (if (eq fmt 'matrix) "-matrix" ""))))
     (list (list target) fmt
           (read-file-name "Write to: " nil nil nil default))))
  (cmacs-stickers--run
   (append (list "export" "--format" (symbol-name format)
                 "-o" (expand-file-name file))
           targets)
   (lambda (result)
     (if (plist-get result :error)
         (message "Sticker export failed: %s" (plist-get result :error))
       (message "Wrote %s (%d pack(s))" (plist-get result :file)
                (plist-get result :packs))))))

;;;; The manager buffer

(defvar-local cmacs-stickers--collapsed nil
  "Hash of section keys (\"COL\" or \"COL/PACK\") that are folded.")

(defvar-local cmacs-stickers--filter nil
  "The search the grid is narrowed to, or nil.")

(defvar-local cmacs-stickers--origin nil
  "The buffer `cmacs-stickers' was called from: RET inserts there.")

(defun cmacs-stickers--section-key ()
  "The section key at point: \"COL\", \"COL/PACK\", or nil."
  (get-text-property (point) 'cmacs-stickers-section))

(defun cmacs-stickers--id-at-point ()
  "The sticker id at point, or nil."
  (or (get-text-property (point) 'cmacs-stickers-id)
      (and (> (point) (point-min))
           (get-text-property (1- (point)) 'cmacs-stickers-id))))

(defun cmacs-stickers--target-at-point ()
  "What an export or rename at point acts on: a pack or a collection key."
  (or (cmacs-stickers--section-key)
      (when-let* ((id (cmacs-stickers--id-at-point)))
        (string-join (seq-take (split-string id "/") 2) "/"))))

(defun cmacs-stickers--insert-heading (key face text extra)
  "Insert a foldable heading for KEY in FACE: TEXT, then dim EXTRA."
  (let ((start (point))
        (folded (gethash key cmacs-stickers--collapsed)))
    (insert (if folded "▸ " "▾ ")
            (propertize text 'face face)
            (if extra (propertize (concat "  " extra) 'face 'cmacs-stickers-dim) "")
            "\n")
    (put-text-property start (point) 'cmacs-stickers-section key)
    folded))

(defvar cmacs-stickers-sticker-map)

(defun cmacs-stickers--insert-grid (stickers)
  "Insert STICKERS as rows of thumbnails that fit the window."
  (let* ((size cmacs-stickers-thumbnail-size)
         (win (get-buffer-window (current-buffer)))
         (px (if win (window-body-width win t) 800))
         (per-row (max 1 (/ px (+ size 12))))
         (col 0))
    (insert "  ")
    (dolist (s stickers)
      (let ((start (point)))
        (let ((img (and (display-images-p)
                        (cmacs-stickers--image (plist-get s :path) size
                                               (plist-get s :id)))))
          (if img
              (insert-image img (format "[%s]" (plist-get s :name)))
            (insert (format "[%s]" (plist-get s :name)))))
        (add-text-properties
         start (point)
         (list 'cmacs-stickers-id (plist-get s :id)
               'help-echo (format "%s%s\n%s / %s%s%s\n%s"
                                  (if (plist-get s :favorite) "★ " "")
                                  (plist-get s :name)
                                  (plist-get s :collection-name)
                                  (plist-get s :pack-name)
                                  (if (plist-get s :tags)
                                      (concat "\ntags: " (string-join (plist-get s :tags) ", "))
                                    "")
                                  (if (plist-get s :mood)
                                      (concat "\nmood: " (plist-get s :mood))
                                    "")
                                  (plist-get s :id))
               'mouse-face 'highlight
               'keymap cmacs-stickers-sticker-map))
        (insert " "))
      (setq col (1+ col))
      (when (= col per-row)
        (setq col 0)
        (insert "\n  ")))
    (insert "\n")))

(defun cmacs-stickers--render ()
  "Draw the library into the current buffer, keeping point's sticker."
  (let ((inhibit-read-only t)
        (keep (or (cmacs-stickers--id-at-point) (cmacs-stickers--section-key)))
        (cols (cmacs-stickers-collections)))
    (erase-buffer)
    (insert (propertize "Stickers" 'face 'bold)
            (propertize (format "  %s\n" (cmacs-stickers-directory))
                        'face 'cmacs-stickers-dim))
    (when cmacs-stickers--filter
      (insert (propertize (format "Showing matches for “%s” -- C-c C-k shows all\n"
                                  cmacs-stickers--filter)
                          'face 'warning)))
    (insert (propertize "RET insert  p paste  w copy  i import  e export  c new pack  a add  t tag  f favourite  d remove  ? help\n\n"
                        'face 'cmacs-stickers-dim))
    (if (null cols)
        (insert "The library is empty.\n\n"
                "Import a libresticker pack with i (a .zip file or a URL),\n"
                "or make a pack of your own with n and add images with a.\n")
      (let ((matches (when cmacs-stickers--filter
                       (let ((h (make-hash-table :test #'equal)))
                         (dolist (s (cmacs-stickers-search cmacs-stickers--filter 2000) h)
                           (puthash (plist-get s :id) t h))))))
        (dolist (c cols)
          (let* ((cid (plist-get c :id))
                 (n (apply #'+ (mapcar (lambda (p) (plist-get p :count))
                                       (plist-get c :packs)))))
            (unless (cmacs-stickers--insert-heading
                     cid 'cmacs-stickers-collection (plist-get c :name)
                     (format "%s · %d pack(s) · %d sticker(s)%s"
                             cid (length (plist-get c :packs)) n
                             (if (member (plist-get c :source) '(nil "local"))
                                 ""
                               (format " · from %s" (or (plist-get c :source-file)
                                                        (plist-get c :source))))))
              (dolist (p (plist-get c :packs))
                (let* ((key (concat cid "/" (plist-get p :id)))
                       (stickers (cmacs-stickers-pack-stickers cid (plist-get p :id)))
                       (shown (if matches
                                  (seq-filter (lambda (s) (gethash (plist-get s :id) matches))
                                              stickers)
                                stickers)))
                  (when (or (null matches) shown)
                    (insert "  ")
                    (unless (cmacs-stickers--insert-heading
                             key 'cmacs-stickers-pack (plist-get p :name)
                             (format "%d%s" (plist-get p :count)
                                     (if (plist-get p :author)
                                         (format " · by %s" (plist-get p :author))
                                       "")))
                      (if shown
                          (cmacs-stickers--insert-grid shown)
                        (insert (propertize "    (empty -- a adds images)\n"
                                            'face 'cmacs-stickers-dim))))))))
            (insert "\n")))))
    (when-let* ((problems (cmacs-stickers-problems)))
      (insert (propertize "Problems\n" 'face 'error))
      (dolist (p problems)
        (insert "  " p "\n")))
    (goto-char (point-min))
    (when keep
      (let ((m (or (text-property-any (point-min) (point-max) 'cmacs-stickers-id keep)
                   (text-property-any (point-min) (point-max) 'cmacs-stickers-section keep))))
        (when m (goto-char m))))))

(defun cmacs-stickers--redisplay-all ()
  "Redraw every manager buffer."
  (dolist (b (buffer-list))
    (with-current-buffer b
      (when (derived-mode-p 'cmacs-stickers-mode)
        (cmacs-stickers--render)))))

(defvar-keymap cmacs-stickers-sticker-map
  :doc "Keys on a sticker in the manager's grid."
  "<mouse-1>" #'cmacs-stickers-mouse-insert)

(defvar-keymap cmacs-stickers-mode-map
  :doc "Keymap for `cmacs-stickers-mode'."
  :parent special-mode-map
  "RET" #'cmacs-stickers-insert-at-point
  "p" #'cmacs-stickers-paste-at-point
  "w" #'cmacs-stickers-copy-at-point
  "v" #'cmacs-stickers-view-at-point
  "TAB" #'cmacs-stickers-toggle-section
  "<backtab>" #'cmacs-stickers-toggle-all
  ;; c / C and g r, not n / N / g: those are Evil motions (search and
  ;; the g prefix), and this map is promoted over Evil's normal state.
  "c" #'cmacs-stickers-new-pack
  "C" #'cmacs-stickers-new-collection
  "a" #'cmacs-stickers-add-images
  "A" #'cmacs-stickers-add-from-clipboard
  "t" #'cmacs-stickers-tag-at-point
  "f" #'cmacs-stickers-toggle-favorite
  "r" #'cmacs-stickers-rename-at-point
  "m" #'cmacs-stickers-move-at-point
  "M-<left>" #'cmacs-stickers-move-earlier
  "M-<right>" #'cmacs-stickers-move-later
  "d" #'cmacs-stickers-remove-at-point
  "i" #'cmacs-stickers-import
  "e" #'cmacs-stickers-export
  "s" #'cmacs-stickers-filter
  "C-c C-k" #'cmacs-stickers-clear-filter
  "+" #'cmacs-stickers-bigger
  "-" #'cmacs-stickers-smaller
  "<right>" #'cmacs-stickers-next
  "<left>" #'cmacs-stickers-previous
  "g r" #'cmacs-stickers-revert
  "?" #'cmacs-stickers-help)

(define-derived-mode cmacs-stickers-mode special-mode "Stickers"
  "Browse and manage the sticker library.
\\{cmacs-stickers-mode-map}"
  (setq-local cmacs-stickers--collapsed (make-hash-table :test #'equal))
  (setq-local revert-buffer-function
              (lambda (&rest _) (cmacs-stickers-refresh t) (cmacs-stickers--render)))
  (setq-local truncate-lines t)
  (setq-local cursor-type 'box))

(cmacs-evil-setup-mode-map cmacs-stickers-mode-map 'cmacs-stickers-mode)

;;;###autoload
(defun cmacs-stickers ()
  "Open the sticker library manager.
RET on a sticker inserts it into the buffer you came from."
  (interactive)
  (let ((origin (current-buffer))
        (buf (get-buffer-create "*Stickers*")))
    (cmacs-stickers-refresh)
    (with-current-buffer buf
      (unless (derived-mode-p 'cmacs-stickers-mode)
        (cmacs-stickers-mode))
      (unless (eq origin buf)
        (setq cmacs-stickers--origin origin)))
    (pop-to-buffer buf)
    (with-current-buffer buf
      (cmacs-stickers--render)
      (cmacs-stickers-next))))

(defun cmacs-stickers--need-id ()
  "The sticker at point, or a `user-error'."
  (or (cmacs-stickers--id-at-point) (user-error "No sticker at point")))

(defun cmacs-stickers-revert ()
  "Re-read the library and redraw."
  (interactive)
  (cmacs-stickers-refresh t)
  (cmacs-stickers--render))

(defun cmacs-stickers-next ()
  "Move to the next sticker in the grid."
  (interactive)
  (let ((here (cmacs-stickers--id-at-point))
        (pos (point)))
    (while (and (< pos (point-max))
                (or (null (get-text-property pos 'cmacs-stickers-id))
                    (equal (get-text-property pos 'cmacs-stickers-id) here)))
      (setq pos (1+ pos)))
    (when (get-text-property pos 'cmacs-stickers-id)
      (goto-char pos))))

(defun cmacs-stickers-previous ()
  "Move to the previous sticker in the grid."
  (interactive)
  (let ((here (cmacs-stickers--id-at-point))
        (pos (point)))
    (while (and (> pos (point-min))
                (or (null (get-text-property pos 'cmacs-stickers-id))
                    (equal (get-text-property pos 'cmacs-stickers-id) here)))
      (setq pos (1- pos)))
    (when-let* ((id (get-text-property pos 'cmacs-stickers-id)))
      (goto-char (or (previous-single-property-change (1+ pos) 'cmacs-stickers-id)
                     pos)))))

(defun cmacs-stickers-insert-at-point ()
  "Insert the sticker at point into the buffer the manager came from.
On a heading, fold or unfold it instead."
  (interactive)
  (if-let* ((id (cmacs-stickers--id-at-point)))
      (let ((target (if (buffer-live-p cmacs-stickers--origin)
                        cmacs-stickers--origin
                      (user-error "No buffer to insert into: open the manager from one"))))
        (with-current-buffer target
          (cmacs-stickers-insert id))
        (when-let* ((w (get-buffer-window target)))
          (select-window w))
        (message "Inserted into %s" (buffer-name target)))
    (cmacs-stickers-toggle-section)))

(defun cmacs-stickers-mouse-insert (event)
  "Insert the clicked sticker (EVENT) into the buffer the manager came from."
  (interactive "e")
  (mouse-set-point event)
  (cmacs-stickers-insert-at-point))

(defun cmacs-stickers--gowl (verb id)
  "Ask the gowl stickers module to VERB (paste or copy) sticker ID."
  (unless (and (fboundp 'gowl-running-p) (gowl-running-p))
    (user-error "This needs `cmacs --gowl' (the gowl stickers module)"))
  (let ((reply (gowl-run-command (format "sticker-%s %s" verb id))))
    (cond ((null reply) (user-error "The gowl stickers module is not loaded"))
          ((string-prefix-p "ERROR" reply)
           (user-error "stickers: %s" (string-trim (substring reply 5))))
          (t reply))))

(defun cmacs-stickers-paste-at-point ()
  "Paste the sticker at point into the window you pick next (gowl).
The paste happens in the gowl window that has focus after this
returns -- so pick the window with the mouse or a focus key within
`cmacs-stickers-paste-delay' seconds."
  (interactive)
  (let ((id (cmacs-stickers--need-id)))
    (message "Focus the window to paste into...")
    (run-at-time cmacs-stickers-paste-delay nil
                 (lambda () (cmacs-stickers--gowl "paste" id)))))

(defun cmacs-stickers-copy-at-point ()
  "Put the sticker at point on the clipboard.
Under gowl, in every form an application may want (its own type, PNG,
and a file URI); otherwise its file path goes to the kill ring."
  (interactive)
  (let ((id (cmacs-stickers--need-id)))
    (if (and (fboundp 'gowl-running-p) (gowl-running-p))
        (progn (cmacs-stickers--gowl "copy" id)
               (message "Sticker copied"))
      (kill-new (plist-get (cmacs-stickers-get id) :path))
      (message "Sticker path copied"))))

(defun cmacs-stickers-view-at-point ()
  "Open the sticker at point's image file."
  (interactive)
  (find-file-other-window (plist-get (cmacs-stickers-get (cmacs-stickers--need-id))
                                     :path)))

(defun cmacs-stickers-toggle-section ()
  "Fold or unfold the collection or pack heading at point."
  (interactive)
  (let ((key (or (cmacs-stickers--section-key)
                 (user-error "Not on a heading"))))
    (if (gethash key cmacs-stickers--collapsed)
        (remhash key cmacs-stickers--collapsed)
      (puthash key t cmacs-stickers--collapsed))
    (cmacs-stickers--render)))

(defun cmacs-stickers-toggle-all ()
  "Fold every collection, or unfold all when any is folded."
  (interactive)
  (if (> (hash-table-count cmacs-stickers--collapsed) 0)
      (clrhash cmacs-stickers--collapsed)
    (dolist (c (cmacs-stickers-collections))
      (puthash (plist-get c :id) t cmacs-stickers--collapsed)))
  (cmacs-stickers--render))

(defun cmacs-stickers--read-collection (prompt &optional default)
  "Read a collection id with PROMPT; DEFAULT when given."
  (completing-read prompt (mapcar (lambda (c) (plist-get c :id))
                                  (cmacs-stickers-collections))
                   nil t nil nil default))

(defun cmacs-stickers--read-pack (prompt)
  "Read a pack as (COLLECTION . PACK) with PROMPT.
Defaults to the pack at point."
  (let* ((here (cmacs-stickers--target-at-point))
         (all (cl-loop for c in (cmacs-stickers-collections)
                       append (cl-loop for p in (plist-get c :packs)
                                       collect (concat (plist-get c :id) "/"
                                                       (plist-get p :id)))))
         (pick (completing-read prompt all nil t nil nil
                                (and here (member here all) here)))
         (parts (split-string pick "/")))
    (cons (car parts) (cadr parts))))

(defun cmacs-stickers-new-collection (name &optional description)
  "Make a new collection NAME (with DESCRIPTION)."
  (interactive (list (read-string "New collection: ")
                     (let ((d (read-string "Description (optional): ")))
                       (unless (string-empty-p d) d))))
  (let ((id (cmacs-stickers-create-collection name description)))
    (cmacs-stickers--render)
    (message "Made collection `%s'" id)))

(defun cmacs-stickers-new-pack (collection name &optional author)
  "Make a new pack NAME in COLLECTION (\"mine\" by default) by AUTHOR."
  (interactive
   (let ((here (car (split-string (or (cmacs-stickers--target-at-point) "mine") "/"))))
     (list (completing-read "Collection: "
                            (cons "mine" (mapcar (lambda (c) (plist-get c :id))
                                                 (cmacs-stickers-collections)))
                            nil nil nil nil here)
           (read-string "Pack name: ")
           (let ((a (read-string "Author (optional): " user-full-name)))
             (unless (string-empty-p a) a)))))
  (let ((id (cmacs-stickers-create-pack collection name author)))
    (cmacs-stickers--render)
    (message "Made pack `%s/%s'" collection id)))

(defun cmacs-stickers--read-tags (prompt &optional initial)
  "Read comma-separated tags with PROMPT, starting from INITIAL."
  (split-string (read-string prompt (and initial (string-join initial ", ")))
                "[ \t]*,[ \t]*" t "[ \t]+"))

(defun cmacs-stickers-add-images (pack files &optional tags)
  "Add image FILES to PACK, a (COLLECTION . PACK) pair, with TAGS.
Still images larger than 512 px are scaled down, as libresticker's
packs are; animations are kept as they are.  In Dired, the marked
files are offered."
  (interactive
   (let ((pk (cmacs-stickers--read-pack "Add to pack: ")))
     (list pk
           (if (derived-mode-p 'dired-mode)
               (dired-get-marked-files)
             (list (read-file-name "Image: " nil nil t)))
           (cmacs-stickers--read-tags "Tags (comma-separated, optional): "))))
  (let ((added 0) (errors nil))
    (dolist (f files)
      (condition-case err
          (progn (cmacs-stickers-add-file (car pack) (cdr pack)
                                          (expand-file-name f) nil tags)
                 (setq added (1+ added)))
        (error (push (format "%s: %s" (file-name-nondirectory f)
                             (error-message-string err))
                     errors))))
    (cmacs-stickers--redisplay-all)
    (message "Added %d sticker(s)%s" added
             (if errors (concat "; " (string-join errors "; ")) ""))))

(defun cmacs-stickers-add-from-clipboard (pack name)
  "Add the image on the clipboard to PACK, a (COLLECTION . PACK), as NAME."
  (interactive (list (cmacs-stickers--read-pack "Add clipboard image to pack: ")
                     (read-string "Name: ")))
  (cmacs-stickers--run
   (list "add" "--collection" (car pack) "--pack" (cdr pack)
         "--name" name "--from-clipboard")
   (lambda (result)
     (if (plist-get result :error)
         (message "Cannot add: %s" (plist-get result :error))
       (cmacs-stickers-refresh t)
       (cmacs-stickers--redisplay-all)
       (message "Added %s" (plist-get result :id))))))

(defcustom cmacs-stickers-screenshot-directory "~/Pictures/Screenshots"
  "Where gowl's screenshot module saves; `cmacs-stickers-add-screenshot'
watches it for the region you capture.  Match the module's
`save-directory' setting."
  :type 'directory)

(defvar cmacs-stickers--screenshot-timer nil
  "The timer waiting for a region screenshot to land, or nil.")

(defun cmacs-stickers--newest-file-since (dir since)
  "The newest PNG in DIR modified after SINCE (a time), or nil."
  (let ((best nil) (best-time since))
    (dolist (f (ignore-errors (directory-files dir t "\\.png\\'" t)))
      (let ((m (file-attribute-modification-time (file-attributes f))))
        (when (time-less-p best-time m)
          (setq best f best-time m))))
    best))

;;;###autoload
(defun cmacs-stickers-add-screenshot ()
  "Drag a region of the screen and make it a sticker.
Starts gowl's area screenshot; when the picture lands in
`cmacs-stickers-screenshot-directory', asks which pack it goes in and
what it is called.  Bigger than 512 pixels is scaled down."
  (interactive)
  (unless (and (fboundp 'gowl-running-p) (gowl-running-p))
    (user-error "This needs `cmacs --gowl' (gowl's screenshot module)"))
  (let ((dir (expand-file-name cmacs-stickers-screenshot-directory))
        (since (current-time))
        (deadline (+ (float-time) 120)))
    (when (timerp cmacs-stickers--screenshot-timer)
      (cancel-timer cmacs-stickers--screenshot-timer))
    (gowl-run-command "screenshot-area")
    (message "Drag a region for the sticker...")
    (setq cmacs-stickers--screenshot-timer
          (run-at-time
           0.5 0.5
           (lambda ()
             (let ((shot (cmacs-stickers--newest-file-since dir since)))
               (cond
                (shot
                 (cancel-timer cmacs-stickers--screenshot-timer)
                 (setq cmacs-stickers--screenshot-timer nil)
                 ;; Give the writer a moment to finish the file.
                 (run-at-time
                  0.3 nil
                  (lambda ()
                    (let ((pk (cmacs-stickers--read-pack "Sticker goes in pack: "))
                          (name (read-string "Sticker name: ")))
                      (cmacs-stickers-add-file (car pk) (cdr pk) shot
                                               (unless (string-empty-p name) name))
                      (cmacs-stickers--redisplay-all)
                      (message "Added the screenshot to %s/%s" (car pk) (cdr pk))))))
                ((> (float-time) deadline)
                 (cancel-timer cmacs-stickers--screenshot-timer)
                 (setq cmacs-stickers--screenshot-timer nil)
                 (message "No screenshot arrived in %s" dir)))))))))

(defvar cmacs-imgedit--handle)
(declare-function cmacs-imgedit-save "cmacs-imgedit-defuns.c" (handle path))

;;;###autoload
(defun cmacs-imgedit-save-as-sticker (pack name &optional tags)
  "Save the image being edited as a sticker NAME in PACK, with TAGS.
PACK is a (COLLECTION . PACK) pair.  The image is flattened to PNG;
larger than 512 pixels is scaled down, as libresticker's packs are."
  (interactive
   (progn
     (unless (bound-and-true-p cmacs-imgedit--handle)
       (user-error "Not in an image editor buffer"))
     (list (cmacs-stickers--read-pack "Save as a sticker in pack: ")
           (read-string "Sticker name: ")
           (cmacs-stickers--read-tags "Tags (comma-separated, optional): "))))
  (let ((tmp (make-temp-file "cmacs-sticker-" nil ".png")))
    (unwind-protect
        (progn
          (cmacs-imgedit-save cmacs-imgedit--handle tmp)
          (message "Added %s"
                   (cmacs-stickers-add-file (car pack) (cdr pack) tmp
                                            (unless (string-empty-p name) name)
                                            tags)))
      (delete-file tmp))
    (cmacs-stickers--redisplay-all)))

(defun cmacs-stickers-tag-at-point ()
  "Rename, retag and set the mood of the sticker at point."
  (interactive)
  (let* ((id (cmacs-stickers--need-id))
         (s (cmacs-stickers-get id))
         (name (read-string "Name: " (plist-get s :name)))
         (tags (cmacs-stickers--read-tags "Tags: " (plist-get s :tags)))
         (mood (completing-read "Mood (empty for none): "
                                cmacs-stickers-moods nil nil (plist-get s :mood))))
    (cmacs-stickers-update id :name name :tags tags :mood mood)
    (cmacs-stickers--render)))

(defun cmacs-stickers-toggle-favorite ()
  "Mark or unmark the sticker at point as a favourite."
  (interactive)
  (let* ((id (cmacs-stickers--need-id))
         (on (not (plist-get (cmacs-stickers-get id) :favorite))))
    (cmacs-stickers-set-favorite id on)
    (message "%s %s" (if on "Favourite:" "No longer a favourite:") id)
    (cmacs-stickers--render)))

(defun cmacs-stickers-rename-at-point ()
  "Rename the pack or collection at point."
  (interactive)
  (let* ((target (or (cmacs-stickers--target-at-point) (user-error "Nothing here to rename")))
         (pack-p (string-search "/" target))
         (name (read-string (format "Rename %s to: " target)))
         (extra (read-string (if pack-p "Author (empty keeps it): "
                               "Description (empty keeps it): "))))
    (cmacs-stickers-rename target name (unless (string-empty-p extra) extra))
    (cmacs-stickers--render)))

(defun cmacs-stickers-move-at-point ()
  "Move the sticker at point into another pack."
  (interactive)
  (let* ((id (cmacs-stickers--need-id))
         (to (cmacs-stickers--read-pack (format "Move %s to pack: " id))))
    (cmacs-stickers-move id (car to) (cdr to))
    (cmacs-stickers--render)))

(defun cmacs-stickers--reorder (delta)
  "Move the sticker at point DELTA places within its pack."
  (let* ((id (cmacs-stickers--need-id))
         (s (cmacs-stickers-get id))
         (ids (mapcar (lambda (x) (plist-get x :id))
                      (cmacs-stickers-pack-stickers (plist-get s :collection)
                                                    (plist-get s :pack))))
         (pos (cl-position id ids :test #'equal)))
    (cmacs-stickers-move id nil nil (max 0 (+ pos delta)))
    (cmacs-stickers--render)))

(defun cmacs-stickers-move-earlier ()
  "Move the sticker at point one place earlier (the first is the cover)."
  (interactive)
  (cmacs-stickers--reorder -1))

(defun cmacs-stickers-move-later ()
  "Move the sticker at point one place later."
  (interactive)
  (cmacs-stickers--reorder 1))

(defun cmacs-stickers-remove-at-point ()
  "Move the sticker, pack or collection at point to the trash."
  (interactive)
  (let ((target (or (cmacs-stickers--id-at-point) (cmacs-stickers--section-key)
                    (user-error "Nothing here to remove"))))
    (when (yes-or-no-p (format "Move %s to the trash? " target))
      (cmacs-stickers-remove target)
      (cmacs-stickers--render)
      (message "Moved %s to the trash" target))))

(defun cmacs-stickers-filter (query)
  "Show only stickers matching QUERY."
  (interactive "sShow stickers matching: ")
  (setq cmacs-stickers--filter (unless (string-empty-p query) query))
  (cmacs-stickers--render))

(defun cmacs-stickers-clear-filter ()
  "Show every sticker again."
  (interactive)
  (setq cmacs-stickers--filter nil)
  (cmacs-stickers--render))

(defun cmacs-stickers-bigger ()
  "Show larger thumbnails."
  (interactive)
  (setq-local cmacs-stickers-thumbnail-size (min 512 (+ cmacs-stickers-thumbnail-size 32)))
  (cmacs-stickers--render))

(defun cmacs-stickers-smaller ()
  "Show smaller thumbnails."
  (interactive)
  (setq-local cmacs-stickers-thumbnail-size (max 32 (- cmacs-stickers-thumbnail-size 32)))
  (cmacs-stickers--render))

(defun cmacs-stickers-help ()
  "Describe the manager's keys."
  (interactive)
  (describe-mode))

(provide 'cmacs-stickers)

;;; cmacs-stickers.el ends here
