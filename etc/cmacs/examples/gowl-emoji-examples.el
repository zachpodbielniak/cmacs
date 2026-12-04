;;; gowl-emoji-examples.el --- Emoji settings, a cookbook  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Settings for emoji under cmacs: gowl's emoji module (Super+space,
;; `:name') and M-x cmacs-emoji-insert.  Each section is one recipe;
;; copy the one you want into your init file.  `setopt' (not `setq')
;; runs each variable's setter, so a change made while gowl runs
;; reaches the module at once.
;; The manual (doc_org/cmacs/emoji.org, and the Info manual) shows these
;; same blocks -- `cmacs-emoji-test-examples-in-docs' fails when the two
;; drift apart, so edit them together.

;;; Code:

;;;; One skin tone for every toned emoji
(setopt cmacs-gowl-emoji-skin-tone 'medium)

;;;; Only copy emoji into an application, never type them
(setopt cmacs-gowl-emoji-copy-only-apps
        '("org.libreoffice.*"))

;;;; Never type: always copy, and paste yourself
(setopt cmacs-gowl-emoji-paste-mode 'copy)

;;;; Keep your own emoji file in your dotfiles
(setopt cmacs-gowl-emoji-custom-file "~/.dotfiles/gowl/emoji.yaml")

;;;; A key of your own for the emoji search
(setopt cmacs-gowl-emoji-key "Super+e")

;;;; Pick an emoji in Emacs with the same recents as gowl's menu
(keymap-global-set "C-c e e" #'cmacs-emoji-insert)
(keymap-global-set "C-c e w" #'cmacs-emoji-copy)

;;;; Switch the emoji module off under cmacs --gowl
(setopt cmacs-gowl-emoji-enabled nil)

;;; gowl-emoji-examples.el ends here
