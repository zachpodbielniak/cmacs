;;; gowl-stickers-examples.el --- Sticker paste rules, a cookbook  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Paste rules for gowl's stickers module under `cmacs --gowl'.  Each
;; section is one recipe; copy the one you want into your init file.
;; `setopt' (not `setq') runs each variable's setter, so a change made
;; while gowl runs reaches the module at once.
;; The manual (doc_org/cmacs/stickers.org, and the Info manual) shows
;; these same blocks -- `cmacs-stickers-test-examples-in-docs' fails
;; when the two drift apart, so edit them together.

;;; Code:

;;;; Add copy-only applications without losing the terminals
(setopt cmacs-gowl-stickers-copy-only-apps-extra
        '("org.libreoffice.*" "org.gnome.TextEditor"))

;;;; Paste only into chat applications
(setopt cmacs-gowl-stickers-paste-mode 'allow
        cmacs-gowl-stickers-paste-apps
        '("im.fluffychat.*" "chat.simplex.*" "com.discordapp.*"
          "org.mozilla.*" "app.zen_browser.*"))

;;;; Never paste: always copy, and paste yourself
(setopt cmacs-gowl-stickers-paste-mode 'copy)

;;;; Paste into a terminal anyway (here: kitty, with its own chord)
(setopt cmacs-gowl-stickers-copy-only-apps
        (remove "kitty" cmacs-gowl-stickers-default-copy-only-apps)
        cmacs-gowl-stickers-paste-chords
        '(("kitty" . "ctrl+shift+v")))

;;;; Leave the pasted sticker on the clipboard
(setopt cmacs-gowl-stickers-restore-clipboard nil)

;;;; A key of your own for the sticker search
(setopt cmacs-gowl-stickers-key "Super+apostrophe")

;;;; Insert stickers into Emacs as Org links everywhere
(setopt cmacs-stickers-insert-style 'link)

;;; gowl-stickers-examples.el ends here
