;;; cmacs-gowl-focus.el --- Prefix-key focus redirection for --gowl  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Replaces the old ESC-timer state machine in cmacs-gowl.c with an
;; Elisp-driven policy.  Three key flavours:
;;
;;   * `cmacs-gowl-prefix-keys' (C-x, C-c, M-x, ...) redirect focus
;;     to Emacs, let the key pass through, then `post-command-hook'
;;     pops focus back to the embed once the command finishes.
;;
;;   * Plain ESC is a hardcoded "sticky" redirect in the C intercept:
;;     it consumes the key, redirects focus to Emacs, and stays there
;;     until the user explicitly returns focus (clicks on the embed,
;;     presses one of the return bindings below, or calls
;;     `gowl-return-focus-to-embed').  This mirrors the pre-Wave-1b
;;     ESC escape-hatch without the 200 ms timer.
;;
;;   * Control+ESC is a regular prefix key that reaches Emacs so it
;;     can be bound to `cmacs-gowl-focus-send-escape-to-embed' — a
;;     command that forwards a literal ESC keypress to the embed.
;;     Use it to send ESC to an app (e.g. Firefox) when focus has
;;     been captured by Emacs.
;;
;; The policy is installed as a `GowlStaticPrefixKeyPolicy' GObject;
;; users who want richer logic can subclass the
;; `GowlPrefixKeyPolicy' interface and set it via
;; `(gobject-set (gowl-compositor) "prefix-key-policy" POLICY)'.

;;; Code:

(require 'cl-lib)

(defgroup cmacs-gowl-focus nil
  "Prefix-key focus redirection under --gowl."
  :group 'cmacs-gowl
  :prefix "cmacs-gowl-focus-")

(defcustom cmacs-gowl-prefix-keys
  '("Control+x"
    "Control+c"
    "Control+g"
    "Control+h"
    "Meta+x"
    "Control+Escape")
  "Key combinations that force focus back to Emacs during --gowl.
Each element is a keybind string parseable by the compositor's
`gowl_keybind_parse' (same grammar as YAML keybinds: modifier tokens
joined by `+', ending with an XKB key name).  When any embedded
Wayland client holds keyboard focus and one of these presses
arrives, the compositor pushes a seat focus redirect so the key
reaches the Emacs client instead.  `post-command-hook' then calls
`gowl-return-focus-to-embed' to restore the saved focus.

`Control+Escape' is included so the Emacs-side binding for that
combo (`cmacs-gowl-focus-send-escape-to-embed', bound globally by
`cmacs-gowl-focus-setup') runs and can forward a literal ESC to
the embed.  Plain `Escape' is NOT here — it's hardcoded in the C
intercept as a sticky redirect (no auto-pop); see the module
commentary.

Set to nil to disable prefix-key redirection entirely (embeds
own keyboard focus uninterrupted, matching standalone gowl)."
  :type '(repeat string)
  :group 'cmacs-gowl-focus)

(defvar cmacs-gowl-focus--installed nil
  "Non-nil when the prefix-key policy is currently installed.
Tracks install state so re-enabling the mode is idempotent.")

(defun cmacs-gowl-focus--install-policy ()
  "Push `cmacs-gowl-prefix-keys' into the compositor.
No-op when gowl isn't running."
  (when (and (fboundp 'gowl-running-p) (gowl-running-p))
    (gowl-set-prefix-key-policy cmacs-gowl-prefix-keys)
    (setq cmacs-gowl-focus--installed t)))

(defun cmacs-gowl-focus--uninstall-policy ()
  "Clear the compositor prefix-key policy."
  (when (and (fboundp 'gowl-running-p) (gowl-running-p))
    (gowl-set-prefix-key-policy nil))
  (setq cmacs-gowl-focus--installed nil))

(defvar cmacs-gowl-focus--redirect-depth nil
  "`recursion-depth' of the command a non-sticky redirect was made for.
Recorded by `cmacs-gowl-focus--pre-command' the first time a command
runs with the redirect active, nil when none is being tracked.  The
redirect is popped only when a command finishes at this depth or
shallower: `post-command-hook' also runs for every command inside the
minibuffer the prefix command opened, and popping on the first of
those (a `self-insert-command' after `M-x') sent the rest of the
command name to the embed.")

(defun cmacs-gowl-focus--depth ()
  "The current command-loop depth, `recursion-depth'.
A function of its own so the tests can stand in for a minibuffer:
natively compiled code calls the primitive directly, past `cl-letf'."
  (recursion-depth))

(defun cmacs-gowl-focus--redirect-pending-p ()
  "Return non-nil when a non-sticky focus redirect is active."
  (and (fboundp 'gowl-focus-redirect-active-p)
       (gowl-focus-redirect-active-p)
       (not (and (fboundp 'gowl-focus-redirect-sticky-p)
                 (gowl-focus-redirect-sticky-p)))))

(defun cmacs-gowl-focus--pre-command ()
  "Remember the depth of the command a prefix-key redirect belongs to.
Called from `pre-command-hook'.  The first command after the push is
the one the prefix key started (`execute-extended-command',
`find-file', ...), at the depth the user was at; a minibuffer it then
opens is one level deeper."
  (if (cmacs-gowl-focus--redirect-pending-p)
      (unless cmacs-gowl-focus--redirect-depth
        (setq cmacs-gowl-focus--redirect-depth (cmacs-gowl-focus--depth)))
    (setq cmacs-gowl-focus--redirect-depth nil)))

(defun cmacs-gowl-focus--post-command ()
  "If a non-sticky focus redirect is active, restore the saved focus.
Called from `post-command-hook' after every command.  Sticky
redirects (plain ESC or explicit `gowl-grant-focus-to-emacs'
calls) are deliberately left alone — the user wanted to stay in
Emacs, not be bounced back to the embed after a single command.
Commands run inside a minibuffer or recursive edit that the prefix
command opened do not pop it: only the prefix command itself
finishing does (see `cmacs-gowl-focus--redirect-depth').
No-op when no redirect is active."
  (if (not (cmacs-gowl-focus--redirect-pending-p))
      (setq cmacs-gowl-focus--redirect-depth nil)
    (when (<= (cmacs-gowl-focus--depth)
              (or cmacs-gowl-focus--redirect-depth (cmacs-gowl-focus--depth)))
      (setq cmacs-gowl-focus--redirect-depth nil)
      (gowl-return-focus-to-embed))))

(defun cmacs-gowl-focus--minibuffer-exit ()
  "Pop a prefix-key redirect once a minibuffer it opened is gone.
Called from `minibuffer-exit-hook', which also runs when the prompt is
aborted with \[keyboard-quit] -- and then the command that opened it
never finishes, so `post-command-hook' would not pop the redirect
until the next key reached Emacs instead of the embed.  The check runs
from a timer, after the minibuffer has really been left; a nested
minibuffer exiting into its parent fails the depth test there."
  (when cmacs-gowl-focus--redirect-depth
    (run-at-time 0 nil #'cmacs-gowl-focus--post-command)))

;; XKB hardware keycode for the Escape key on PC keyboards
;; (evdev KEY_ESC = 1; wlroots uses the +8 convention, giving 9).
;; Hardcoded because `gowl-send-key' takes a keycode, not a keysym,
;; and ESC's position is stable across common keymaps.  It takes the
;; XKB code and subtracts the 8 itself; until 2026-12 it did not, and
;; this 9 reached the embed as evdev 9, the `8' key (Ctrl+8 with C-ESC
;; still held).
(defconst cmacs-gowl-focus--escape-keycode 9
  "XKB hardware keycode for the Escape key.")

(defun cmacs-gowl-focus-send-escape-to-embed ()
  "Send a literal ESC keypress to the focused embed.
Bound to Control+Escape so the prefix-key policy steals focus
from the embed, Emacs receives the C-ESC, and this command
forwards a bare ESC to the app (e.g. Firefox) before handing
focus back.  No-op when no focus redirect is active and no
embed is focused."
  (interactive)
  (when (and (fboundp 'gowl-running-p) (gowl-running-p))
    ;; Return focus to the embed first so gowl-send-key targets
    ;; the client that wanted the ESC, not the Emacs surface.
    (when (and (fboundp 'gowl-focus-redirect-active-p)
               (gowl-focus-redirect-active-p))
      (gowl-return-focus-to-embed))
    (gowl-send-key cmacs-gowl-focus--escape-keycode t)
    (gowl-send-key cmacs-gowl-focus--escape-keycode nil)))

(defun cmacs-gowl-focus-apply-prefix-keys ()
  "Re-push `cmacs-gowl-prefix-keys' into the compositor.
Call after `setq'-ing the defcustom at runtime."
  (interactive)
  (cmacs-gowl-focus--install-policy))

(defun cmacs-gowl-focus-setup ()
  "Install the prefix-key policy, post-command hook, and C-ESC bind.
Idempotent: safe to call multiple times."
  (cmacs-gowl-focus--install-policy)
  (add-hook 'pre-command-hook #'cmacs-gowl-focus--pre-command)
  (add-hook 'post-command-hook #'cmacs-gowl-focus--post-command)
  (add-hook 'minibuffer-exit-hook #'cmacs-gowl-focus--minibuffer-exit)
  ;; Global binding so the command runs regardless of which
  ;; buffer is current when C-ESC arrives at Emacs.
  (global-set-key (kbd "C-<escape>")
                  #'cmacs-gowl-focus-send-escape-to-embed))

(defun cmacs-gowl-focus-teardown ()
  "Uninstall the prefix-key policy, post-command hook, and C-ESC bind."
  (remove-hook 'pre-command-hook #'cmacs-gowl-focus--pre-command)
  (remove-hook 'post-command-hook #'cmacs-gowl-focus--post-command)
  (remove-hook 'minibuffer-exit-hook #'cmacs-gowl-focus--minibuffer-exit)
  (setq cmacs-gowl-focus--redirect-depth nil)
  (when (eq (global-key-binding (kbd "C-<escape>"))
            #'cmacs-gowl-focus-send-escape-to-embed)
    (global-unset-key (kbd "C-<escape>")))
  (cmacs-gowl-focus--uninstall-policy))

(provide 'cmacs-gowl-focus)
;;; cmacs-gowl-focus.el ends here
