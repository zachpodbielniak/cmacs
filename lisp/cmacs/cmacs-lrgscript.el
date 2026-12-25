;;; cmacs-lrgscript.el --- Emacs Lisp scripting for libregnum  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Emacs Lisp is a first-class libregnum scripting language inside cmacs.  The
;; C subsystem (`--with-cmacs-lrgscript') implements an LrgScripting backend
;; that routes into the live Emacs Lisp VM and registers it with libregnum's
;; scripting manager, so a scene node (or a whole game -- see the game layer)
;; can be scripted in `.el'.
;;
;; A node script defines up to three hook functions; libregnum's
;; LrgScriptComponent calls them over the lifetime of the node:
;;
;;   (defun lrg-script-start ()        ; once, when the node is attached
;;     ...)
;;   (defun lrg-script-update (delta)  ; every frame, DELTA seconds elapsed
;;     ...)
;;   (defun lrg-script-detach ()       ; once, when the node is detached
;;     ...)
;;
;; libregnum looks the hooks up by the canonical underscore names
;; (`lrg_script_start' etc.); the backend also accepts the idiomatic
;; hyphenated names above, so write elisp naturally.
;;
;; CAVEAT (single obarray): unlike Lua's per-state sandbox, every elisp script
;; context shares Emacs's one global obarray.  Two scripts that both define
;; `lrg-script-update' will clash -- the last loaded wins.  For more than one
;; scripted node, dispatch from a single set of hooks (e.g. keyed on the node)
;; or give each script a unique function prefix and a thin
;; `lrg-script-update' shim.  A whole game is best authored through the game
;; layer, which owns its loop hooks.

;;; Code:

(require 'cl-lib)

;; The --with-cmacs-gi bridge, a C primitive: the draw helpers below reach the
;; whole graylib/libregnum engine through it.  It loads a namespace by itself.
(declare-function gi-call "cmacs-gi.c" (namespace function &rest args))
(declare-function gi-require "cmacs-gi.c" (namespace &optional version))
(declare-function gi-method "cmacs-gi.c" (object method &rest args))
(declare-function cmacs-libregnum-mode "cmacs-libregnum" ())
(declare-function cmacs-libregnum-game-mode "cmacs-libregnum" (&optional arg))
(declare-function cmacs-libregnum-fit-window "cmacs-libregnum" (&optional buffer))
(declare-function cmacs-lrgscript-game-view "cmacs-lrgscript-game-defuns.c" (id))
(declare-function cmacs-lrgscript-game-world "cmacs-lrgscript-game-defuns.c" (id))
(declare-function cmacs-lrgscript-game-renderer "cmacs-lrgscript-game-defuns.c"
                  (id))
(declare-function cmacs-lrgscript-game-load-level
                  "cmacs-lrgscript-game-defuns.c"
                  (id file &optional quality scripts))
(defvar cmacs-lrgscript-game)
(declare-function cmacs-libregnum-editor-attach-script "src/cmacs-libregnum")
(declare-function cmacs-lrgscript-run-game "src/cmacs-lrgscript")
(declare-function cmacs-lrgscript-available-p "src/cmacs-lrgscript")

(defconst cmacs-lrgscript-language 5
  "The `LrgScriptLanguage' integer for the Emacs Lisp backend.
Matches `LRG_SCRIPT_LANGUAGE_ELISP' in libregnum.  Pass this as the LANGUAGE
argument to `cmacs-libregnum-editor-attach-script'.")

(defun cmacs-lrgscript-available-p* ()
  "Return non-nil if the elisp scripting backend is compiled in and registered.
Elisp wrapper around the C `cmacs-lrgscript-available-p'; returns nil (rather
than signalling `void-function') when the subsystem is absent."
  (and (bound-and-true-p IS-CMACS-LRGSCRIPT)
       (fboundp 'cmacs-lrgscript-available-p)
       (cmacs-lrgscript-available-p)))

;;;###autoload
(defmacro cmacs-lrgscript-define-node-script (&rest body)
  "Define the node-script hooks from BODY, a plist of :start/:update/:detach.
Each value is a function; :update receives the frame DELTA.  Expands to the
canonically-named `lrg-script-start' / `lrg-script-update' / `lrg-script-detach'
defuns libregnum drives.  Only the provided hooks are defined.  Example:

  (cmacs-lrgscript-define-node-script
   :update (lambda (delta)
             (cmacs-lrgscript-node-rotate (* 90 delta))))"
  (let ((start (plist-get body :start))
        (update (plist-get body :update))
        (detach (plist-get body :detach))
        (forms '()))
    (when detach
      (push `(defun lrg-script-detach () (funcall ,detach)) forms))
    (when update
      (push `(defun lrg-script-update (delta) (funcall ,update delta)) forms))
    (when start
      (push `(defun lrg-script-start () (funcall ,start)) forms))
    `(progn ,@forms)))

;;;###autoload
(defun cmacs-lrgscript-attach (buffer node-id path)
  "Attach the elisp script at PATH to NODE-ID in libregnum editor BUFFER.
Thin wrapper over `cmacs-libregnum-editor-attach-script' that selects the elisp
backend.  The script's `lrg-script-start/update/detach' hooks then run when the
level plays."
  (unless (cmacs-lrgscript-available-p*)
    (user-error "cmacs-lrgscript: elisp scripting backend not available"))
  (cmacs-libregnum-editor-attach-script
   buffer node-id cmacs-lrgscript-language path))

;;; ------------------------------------------------------------------
;;; Game authoring
;;;
;;; `cmacs-lrgscript-run-game' (a C DEFUN) hosts a whole libregnum game in a
;;; buffer, driven by a plist of loop hooks.  The helpers below wrap the hooks
;;; so a signalling hook is logged (not silently swallowed), and expose the
;;; engine's drawing API to elisp.
;;;
;;; RENDERING is done from the `:draw' hook through the GObject-Introspection
;;; bridge (`--with-cmacs-gi'): the *entire* graylib/libregnum draw API is
;;; callable from elisp, so no bespoke draw primitives are needed.  The thin
;;; wrappers below cover the common cases; anything else is one `gi-call'
;;; away: (gi-call "Graylib" "draw_ring" ...).  Draw calls are only valid
;;; inside `:draw' (the engine render target is bound then).
;;;
;;; INPUT comes from what Emacs forwards to the game (mouse in C, keys through
;;; `cmacs-libregnum-game-mode') and is read with `cmacs-lrgscript-key-down-p'
;;; and its siblings.  The game has no window of its own, so raylib's own
;;; `input_is_key_down' never sees a key.
;;; ------------------------------------------------------------------

(defgroup cmacs-lrgscript nil
  "Libregnum games and scripts in Emacs Lisp."
  :group 'cmacs)

(defcustom cmacs-lrgscript-level-quality 'low
  "How well `cmacs-lrgscript-play' draws a level, unless it is told.
One of the levels of libregnum's LrgRenderQuality, or nil for what the level
file asks for.  The game shares its thread with the rest of Emacs: `low' is
the level that leaves time for it on most machines."
  :type '(choice (const :tag "What the level says" nil)
                 (const off) (const low) (const medium) (const high)
                 (const ultra) (const photoreal)))

(defun cmacs-lrgscript--wrap-hook (fn label)
  "Wrap FN so a signalled error is caught and logged with LABEL, not propagated.
Keeps a buggy hook from tearing down the frame loop.  A hook runs every
frame, so an error is shown in *Messages* when it is first seen and again
only after a different one."
  (when fn
    (let ((last nil))
      (lambda (&rest args)
        (condition-case err
            (apply fn args)
          (error
           (unless (equal err last)
             (setq last err)
             (message "cmacs-lrgscript: %s hook: %s" label
                      (error-message-string err)))
           nil))))))

(defvar-local cmacs-lrgscript--baker nil
  "The process preparing this buffer's level, if there is one.")

(defun cmacs-lrgscript--stop-baker ()
  "Stop preparing the current buffer's level."
  (when (process-live-p cmacs-lrgscript--baker)
    (process-put cmacs-lrgscript--baker 'stopped t)
    (delete-process cmacs-lrgscript--baker)))

(defun cmacs-lrgscript--bake (file buffer progress done)
  "Prepare the level FILE for BUFFER in another process.
Its meshes, textures and skies are made there, into libregnum's asset cache,
which can take minutes the first time and a moment afterwards.  Call PROGRESS
with (PERCENT NAME) now and then, and DONE with nil or an error message."
  (let ((stderr (generate-new-buffer " *cmacs-lrgscript-bake-stderr*")))
    (with-current-buffer buffer
      (add-hook 'kill-buffer-hook #'cmacs-lrgscript--stop-baker nil t)
      (setq cmacs-lrgscript--baker
            (make-process
             :name "cmacs-lrgscript-bake"
             :command (list (expand-file-name invocation-name
                                              invocation-directory)
                            "-Q" "--batch" "--eval"
                            (prin1-to-string
                             `(cmacs-lrgscript--bake-level ,file)))
             :connection-type 'pipe
             :noquery t
             :stderr stderr
             :filter
             (lambda (_process text)
               (when (string-match
                      "\\(?:\\`\\|\n\\)\\([0-9]+\\) \\([^\n]*\\)\n?\\'"
                      text)
                 (funcall progress (string-to-number (match-string 1 text))
                          (match-string 2 text))))
             :sentinel
             (lambda (process _event)
               (unless (process-live-p process)
                 (let ((why (unless (eql 0 (process-exit-status process))
                              (cmacs-lrgscript--last-line stderr))))
                   (kill-buffer stderr)
                   (when (and (buffer-live-p buffer)
                              (not (process-get process 'stopped)))
                     (funcall done why))))))))
    (when-let* ((process (get-buffer-process stderr)))
      (set-process-query-on-exit-flag process nil)
      (set-process-sentinel process #'ignore))))

(defun cmacs-lrgscript--last-line (buffer)
  "Return the last line of BUFFER that says anything."
  (with-current-buffer buffer
    (goto-char (point-max))
    (if (re-search-backward "[^ \t\n]" nil t)
        (string-trim (buffer-substring (line-beginning-position)
                                       (line-end-position)))
      "the process that prepares the level failed")))

(defun cmacs-lrgscript--draw-status (width height text detail)
  "Draw TEXT and DETAIL in the middle of a WIDTH by HEIGHT canvas."
  (cmacs-lrgscript-clear '(16 18 24))
  (let ((size 22))
    (cmacs-lrgscript-draw-text
     text (/ (- width (cmacs-lrgscript-text-width text size)) 2)
     (- (/ height 2) size) size '(220 224 232))
    (when detail
      (cmacs-lrgscript-draw-text
       detail (/ (- width (cmacs-lrgscript-text-width detail 12)) 2)
       (+ (/ height 2) 12) 12 '(140 148 164)))))

;;;###autoload
(cl-defun cmacs-lrgscript-play (&key buffer
                                     startup update fixed-update draw
                                     shutdown focus-gained focus-lost
                                     (title "cmacs-lrgscript game")
                                     (width 640) (height 480) (fit t)
                                     level (quality cmacs-lrgscript-level-quality)
                                     scripts)
  "Author and run a complete libregnum game from Emacs Lisp.
Each of STARTUP, UPDATE, FIXED-UPDATE, DRAW, SHUTDOWN, FOCUS-GAINED and
FOCUS-LOST is a function (see the manual for their contracts); an error in one
is reported in *Messages* and the game goes on.  BUFFER, by default one named
after TITLE, becomes the game's: it is shown, and its keys go to the game
\(`cmacs-libregnum-game-mode').  Returns the integer game id.

DRAW draws on a canvas of WIDTH by HEIGHT, which is scaled to the window and
centred in it.  With FIT nil it draws on the view itself, whose size follows
the window: see `cmacs-lrgscript-game-view'.

LEVEL is the file of a libregnum 3D level (.rlevel).  It is prepared in
another process while a loading screen is shown, then loaded, stepped and
drawn, with DRAW on top of it; STARTUP and the other hooks run once it is in.
Get at it with `cmacs-lrgscript-game-world' and
`cmacs-lrgscript-game-renderer'.  QUALITY is how well it is drawn
\(`cmacs-lrgscript-level-quality').  A level can bring scripts, some of them
native code; they are left out unless SCRIPTS is non-nil, which gives the file
the same trust as a program you start.  (libregnum 0.35 does not start the
scripts of a 3D level yet, so for now that changes nothing.)

Recommended model: build your scene in STARTUP, advance game state in
FIXED-UPDATE, and render in DRAW (via the `cmacs-lrgscript-draw-*' helpers or
`gi-call').  Requires a graphical frame, or `emacs --lrg'."
  (unless (cmacs-lrgscript-available-p*)
    (user-error "cmacs-lrgscript: elisp scripting backend not available"))
  (require 'cmacs-libregnum)
  ;; So that `gi-method' knows the engine's objects from the first hook on.
  (gi-require "Libregnum")
  (when level
    (setq level (expand-file-name level))
    (when (file-remote-p level)
      (user-error "Cannot play a level on another machine: %s" level))
    (unless (file-readable-p level)
      (user-error "Cannot read the level %s" level)))
  (let* ((buf (get-buffer-create (or buffer (format "*%s*" title))))
         ;; nil once the hooks may run; before that what to show.
         (status (and level (list "Preparing the level" nil)))
         (gate (lambda (fn) (and fn (lambda (&rest args)
                                      (unless status (apply fn args))))))
         (startup* (cmacs-lrgscript--wrap-hook startup "startup"))
         (draw* (cmacs-lrgscript--wrap-hook draw "draw"))
         (id nil))
    (with-current-buffer buf
      (cmacs-lrgscript--stop-baker)
      (unless (derived-mode-p 'cmacs-libregnum-mode)
        (cmacs-libregnum-mode))
      (setq id
            (cmacs-lrgscript-run-game
             buf
             (list :fit fit
                   :startup (and (not level) startup*)
                   :update (funcall gate (cmacs-lrgscript--wrap-hook
                                          update "update"))
                   :fixed-update (funcall gate (cmacs-lrgscript--wrap-hook
                                                fixed-update "fixed-update"))
                   :draw (cmacs-lrgscript--wrap-hook
                          (lambda ()
                            (if status
                                (cmacs-lrgscript--draw-status
                                 width height (car status) (cadr status))
                              (when draw* (funcall draw*))))
                          "draw")
                   :shutdown (cmacs-lrgscript--wrap-hook shutdown "shutdown")
                   :focus-gained (cmacs-lrgscript--wrap-hook
                                  focus-gained "focus-gained")
                   :focus-lost (cmacs-lrgscript--wrap-hook
                                focus-lost "focus-lost")
                   :level-ready
                   (lambda (why)
                     (if (null why)
                         (progn (setq status nil)
                                (when startup* (funcall startup*)))
                       (setq status (list "The level could not be loaded" why))
                       (message "cmacs-lrgscript: %s: %s" level why))))
             title width height))
      ;; After the view and the game: it forwards keys to what is loaded.
      (cmacs-libregnum-game-mode 1)
      (when level
        (cmacs-lrgscript--bake
         level buf
         (lambda (percent name)
           (setq status (list (format "Preparing the level: %d%%" percent)
                              name)))
         (lambda (why)
           (cond
            ;; The buffer may have gone on to another game.
            ((null (cmacs-lrgscript-game-view id)))
            (why
             (setq status (list "The level could not be prepared" why))
             (message "cmacs-lrgscript: %s: %s" level why))
            (t
             (setq status (list "Loading the level" nil))
             (cmacs-lrgscript-game-load-level
              id level (and quality (symbol-name quality)) scripts)))))))
    (pop-to-buffer-same-window buf)
    (cmacs-libregnum-fit-window buf)
    id))

;;; Drawing helpers (call only inside a :draw hook).  Thin wrappers over the
;;; graylib GI namespace; a colour is (R G B A), each 0-255.

(defvar cmacs-lrgscript--colors (make-hash-table :test #'equal)
  "RGBA lists and the GrlColor each became.")

(defun cmacs-lrgscript--color (rgba)
  "Return the GrlColor for RGBA, a list (R G B A) of 0-255 ints (A optional)."
  (or (gethash rgba cmacs-lrgscript--colors)
      (progn
        ;; A game that fades makes new ones all the time.
        (when (> (hash-table-count cmacs-lrgscript--colors) 1000)
          (clrhash cmacs-lrgscript--colors))
        (puthash (copy-sequence rgba)
                 (gi-call "Graylib" "Color.new"
                          (nth 0 rgba) (nth 1 rgba) (nth 2 rgba)
                          (or (nth 3 rgba) 255))
                 cmacs-lrgscript--colors))))

(defun cmacs-lrgscript-clear (rgba)
  "Clear the render target to colour RGBA.  Call first in your :draw hook.
Not over a level: it would be gone."
  (gi-call "Graylib" "draw_clear_background" (cmacs-lrgscript--color rgba)))

(defun cmacs-lrgscript-draw-rect (x y w h rgba)
  "Draw a filled rectangle at X,Y of size W,H in colour RGBA."
  (gi-call "Graylib" "draw_rectangle"
           (round x) (round y) (round w) (round h)
           (cmacs-lrgscript--color rgba)))

(defun cmacs-lrgscript-draw-line (x1 y1 x2 y2 rgba)
  "Draw a line from X1,Y1 to X2,Y2 in colour RGBA."
  (gi-call "Graylib" "draw_line"
           (round x1) (round y1) (round x2) (round y2)
           (cmacs-lrgscript--color rgba)))

(defun cmacs-lrgscript-draw-circle (x y radius rgba)
  "Draw a filled circle centred at X,Y with RADIUS in colour RGBA."
  (gi-call "Graylib" "draw_circle"
           (round x) (round y) radius (cmacs-lrgscript--color rgba)))

(defun cmacs-lrgscript-draw-text (text x y size rgba)
  "Draw TEXT at X,Y at font SIZE in colour RGBA.
The font is raylib's own, which has Latin letters only."
  (gi-call "Graylib" "draw_text"
           text (round x) (round y) (round size)
           (cmacs-lrgscript--color rgba)))

(defun cmacs-lrgscript-text-width (text size)
  "Return how wide `cmacs-lrgscript-draw-text' draws TEXT at SIZE."
  (gi-call "Graylib" "measure_text" text (round size)))

;;; Input helpers (call from any hook; `pressed' is true for one frame, so
;;; ask in :update rather than in :fixed-update, which may run twice or not
;;; at all in a frame).

(defvar cmacs-lrgscript--input nil
  "The LrgInputManager.")

(defun cmacs-lrgscript--input (method &rest args)
  "Call METHOD of libregnum's input manager with ARGS."
  (apply #'gi-method
         (or cmacs-lrgscript--input
             (setq cmacs-lrgscript--input
                   (gi-call "Libregnum" "InputManager.get_default")))
         method args))

(defun cmacs-lrgscript--key (key)
  "Return what libregnum calls KEY.
A character stands for the key it is on, a symbol is a member of GrlKey
\(left, space, enter, f1, a, ...), and an integer that is no lower-case letter
is one of GrlKey's values already."
  (if (and (integerp key) (<= ?a key ?z)) (- key 32) key))

(defun cmacs-lrgscript-key-down-p (key)
  "Return non-nil while KEY is held: a character or a symbol such as `left'.
Emacs has no key releases, so a key counts as held for a moment after its
last repeat (`cmacs-libregnum-game-key-release-delay')."
  (cmacs-lrgscript--input "is_key_down" (cmacs-lrgscript--key key)))

(defun cmacs-lrgscript-key-pressed-p (key)
  "Return non-nil in the one frame in which KEY goes down.
KEY is as for `cmacs-lrgscript-key-down-p'."
  (cmacs-lrgscript--input "is_key_pressed" (cmacs-lrgscript--key key)))

(defun cmacs-lrgscript-mouse-down-p (&optional button)
  "Return non-nil while mouse BUTTON is held: `left', `right' or `middle'."
  (cmacs-lrgscript--input "is_mouse_button_down" (or button 'left)))

(defun cmacs-lrgscript-mouse-pressed-p (&optional button)
  "Return non-nil in the one frame in which mouse BUTTON goes down.
BUTTON is `left' (the default), `right' or `middle'."
  (cmacs-lrgscript--input "is_mouse_button_pressed" (or button 'left)))

(defun cmacs-lrgscript-mouse-position ()
  "Return the pointer's place as (X . Y), in the units DRAW draws in.
Only from a hook of a game."
  (pcase-let ((`(,x ,y) (cmacs-lrgscript--input "get_mouse_position"))
              (`(,_w ,_h ,scale ,ox ,oy)
               (cmacs-lrgscript-game-view cmacs-lrgscript-game)))
    (cons (/ (- x ox) scale) (/ (- y oy) scale))))

(provide 'cmacs-lrgscript)
;;; cmacs-lrgscript.el ends here
