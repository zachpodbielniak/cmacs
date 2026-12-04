;;; cmacs-stickers-tools.el --- The sticker library as registered capabilities  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; What an agent may do with the sticker library (cmacs-stickers.el):
;; look in it, and import a zip into it; and look up emoji
;; (cmacs-gowl-emoji.el) by name or keyword.
;;
;; There is deliberately no tool that pastes or inserts a sticker or an
;; emoji: that puts something into a window, and an agent drives only
;; windows it owns (AGENTS.md, staged windows).  A person pastes from Super+space.
;;
;; `sticker_import' adds a new collection.  It is marked irreversible
;; for the action log because the collection's id is only known once
;; the import finished; the person removes it from the manager (`d'),
;; which moves it to the trash.

;;; Code:

(require 'cmacs-brigade-registry)

(declare-function cmacs-stickers-search "cmacs-stickers-defuns.c" (query &optional limit))
(declare-function cmacs-stickers-collections "cmacs-stickers-defuns.c" ())
(declare-function cmacs-stickers-import "cmacs-stickers" (source &optional name))

(defun cmacs-stickers-tools--ready ()
  "Signal unless this build has the sticker library."
  (unless (fboundp 'cmacs-stickers-collections)
    (error "This cmacs was built without --with-cmacs-stickers")))

(cmacs-brigade-deftool sticker-search
  "Find stickers in the user's sticker library by name, tag, mood, pack or
collection.  Every word must match.  Returns one line per sticker: its id
(COLLECTION/PACK/FILE), name, pack and tags.  An empty query lists the
favourites and recently used stickers first."
  ((query string "Words to look for; empty for favourites and recent")
   (limit integer "At most this many (default 50)" :optional t))
  :group 'stickers
  :example "emacsctl tool sticker search query=objection"
  (cmacs-stickers-tools--ready)
  (let ((hits (cmacs-stickers-search (or query "")
                                     (if (and (integerp limit) (> limit 0)) limit 50))))
    (if (null hits)
        "No sticker matches."
      (mapconcat (lambda (s)
                   (format "%s\t%s\t%s / %s%s"
                           (plist-get s :id) (plist-get s :name)
                           (plist-get s :collection-name) (plist-get s :pack-name)
                           (if (plist-get s :tags)
                               (concat "\t" (string-join (plist-get s :tags) ", "))
                             "")))
                 hits "\n"))))

(cmacs-brigade-deftool sticker-collections
  "List the sticker library's collections and their packs, with counts."
  ()
  :group 'stickers
  :example "emacsctl tool sticker collections"
  (cmacs-stickers-tools--ready)
  (let ((cols (cmacs-stickers-collections)))
    (if (null cols)
        "The sticker library is empty."
      (mapconcat
       (lambda (c)
         (concat (format "%s (%s, from %s)" (plist-get c :id) (plist-get c :name)
                         (plist-get c :source))
                 (mapconcat (lambda (p)
                              (format "\n  %s/%s  %s  %d sticker(s)"
                                      (plist-get c :id) (plist-get p :id)
                                      (plist-get p :name) (plist-get p :count)))
                            (plist-get c :packs) "")))
       cols "\n"))))

(cmacs-brigade-deftool sticker-import
  "Import a sticker zip into the user's library as a new collection: a
libresticker pack (pack.json), the app's export (libresticker-stickers.json)
or a Matrix image pack (*-matrix.zip).  FILE is a local path.  Runs in the
background; the reply says it started, and the user sees the result."
  ((file string "The zip, a local file name"))
  :group 'stickers :destructive t
  :undo '(irreversible "the new collection's id is only known after the import; the user removes it in M-x cmacs-stickers (d moves it to the trash)")
  (cmacs-stickers-tools--ready)
  (require 'cmacs-stickers)
  (let ((path (expand-file-name file)))
    (unless (file-readable-p path)
      (error "No such file: %s" path))
    (cmacs-stickers-import path)
    (format "Importing %s in the background." (file-name-nondirectory path))))

(declare-function cmacs-emoji-search "cmacs-emoji-defuns.c" (query &optional limit))

(cmacs-brigade-deftool emoji-search
  "Find emoji by name or keyword (CLDR's, and the user's own from
emoji.yaml, which may also hold kaomoji).  Every word must match.  Returns
one line per emoji: the emoji itself, its name, its group and keywords --
so an answer can include the right one.  Nothing is inserted anywhere."
  ((query string "Words to look for, e.g. \"thumbs up\" or \"fire\"")
   (limit integer "At most this many (default 20)" :optional t))
  :group 'stickers
  :example "emacsctl tool emoji search query=fire"
  (unless (fboundp 'cmacs-emoji-search)
    (error "This cmacs was built without --with-cmacs-stickers"))
  (let ((hits (cmacs-emoji-search (or query "")
                                  (if (and (integerp limit) (> limit 0)) limit 20))))
    (if (null hits)
        "No emoji matches."
      (mapconcat (lambda (e)
                   (format "%s\t%s\t%s\t%s"
                           (plist-get e :text) (plist-get e :name)
                           (plist-get e :group)
                           (string-join (plist-get e :keywords) ", ")))
                 hits "\n"))))

(provide 'cmacs-stickers-tools)

;;; cmacs-stickers-tools.el ends here
