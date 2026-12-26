;;; cmacs-ai-harness-tests.el --- Tests for cmacs-ai-harness -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; What can be asserted without a model behind it: that the bridge builds
;; and tears down, that the buffer's prompt region behaves, that the
;; export naming is what it claims, and that completion comes from the
;; library rather than from a regexp here.
;;
;; Guarded with `fboundp' rather than `cmacs-feature-p', which is void in
;; a per-file test run and would skip the whole suite silently.

;;; Code:

(require 'ert)
(require 'cmacs)
(require 'cl-lib)

(when (locate-library "cmacs-ai-harness")
  (require 'cmacs-ai-harness nil t))

;; So that a compiled `let' of one binds the option.
(defvar cmacs-ai-harness-provider)
(defvar cmacs-ai-harness-enable-tools)
(defvar cmacs-ai-harness-import-native-context)
(defvar cmacs-ai-harness-native-context-limit)

(defmacro cmacs-ai-harness-tests--with-session (&rest body)
  "Run BODY in a live harness buffer, freed afterwards.

Uses `ollama' because building the client must not need a key or a
network: nothing here sends anything, and a provider that refused to be
constructed would make every test below skip for the wrong reason."
  (declare (indent 0))
  `(let ((buf (cmacs-ai-harness--start 'ollama nil temporary-file-directory)))
     (unwind-protect
         (with-current-buffer buf ,@body)
       (with-current-buffer buf
         (when cmacs-ai-harness--handle
           (ignore-errors (cmacs-ai-harness-free cmacs-ai-harness--handle))
           (setq cmacs-ai-harness--handle nil)))
       (kill-buffer buf))))

(ert-deftest cmacs-ai-harness-entry-points-are-commands ()
  "The three M-x entry points exist and are interactive."
  (skip-unless (fboundp 'cmacs-ai-harness))
  (should (commandp 'cmacs-ai-harness))
  (should (commandp 'cmacs-ai-harness-with-provider))
  (should (commandp 'cmacs-ai-harness-with-provider-in-directory)))

(ert-deftest cmacs-ai-harness-bridge-is-bound ()
  "Every DEFUN the Elisp side calls is actually compiled in.

A `declare-function' satisfies the byte-compiler and loads nothing, so a
missing DEFUN is a void-function at the first keystroke rather than a
build error."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (dolist (f '(cmacs-ai-harness-new
               cmacs-ai-harness-free
               cmacs-ai-harness-set-callback
               cmacs-ai-harness-send-input
               cmacs-ai-harness-cancel
               cmacs-ai-harness-clear
               cmacs-ai-harness-busy-p
               cmacs-ai-harness-activity
               cmacs-ai-harness-block-count
               cmacs-ai-harness-block-at
               cmacs-ai-harness-block-render
               cmacs-ai-harness-set-expanded
               cmacs-ai-harness-export
               cmacs-ai-harness-export-extension
               cmacs-ai-harness-complete
               cmacs-ai-harness-commands
               cmacs-ai-harness-working-directory
               cmacs-ai-harness-set-working-directory
               cmacs-ai-harness-provider-name
               cmacs-ai-harness-model))
    (should (fboundp f))))

(ert-deftest cmacs-ai-harness-rejects-an-unknown-provider ()
  "A typo is an error, not a silent fallback to Claude.

ai_provider_type_from_string() defaults rather than failing, which for a
typed provider name means the run happens -- and bills -- somewhere the
user did not ask for."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (should-error (cmacs-ai-harness-new 'cluade nil nil)))

(ert-deftest cmacs-ai-harness-starts-in-the-directory-it-was-given ()
  "The working directory is the agent's project, so it must be exact."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (should (equal (file-name-as-directory
                    (cmacs-ai-harness-working-directory
                     cmacs-ai-harness--handle))
                   (file-name-as-directory
                    (expand-file-name temporary-file-directory))))))

(ert-deftest cmacs-ai-harness-prompt-region-round-trips ()
  "The prompt region is editable and reads back what was put in it.

The transcript above it is read-only by text property, so a set/get that
worked by `buffer-string' would pass while the user could not type."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (cmacs-ai-harness-set-prompt "refactor the parser")
    (should (equal (cmacs-ai-harness-prompt-string) "refactor the parser"))
    (cmacs-ai-harness-set-prompt "")
    (should (equal (cmacs-ai-harness-prompt-string) ""))))

(ert-deftest cmacs-ai-harness-prompt-boundary-is-where-it-claims ()
  "The separator is read-only; the prompt after it is not.

Asserted as the text property rather than by trying an insertion: with no
blocks yet, `point-min' sits *before* the protected run, and inserting
there is allowed by ordinary front-stickiness -- so an insertion test
passes for a reason that has nothing to do with the boundary.  What
matters is that the marker glyph cannot be edited and the character after
it can, which is exactly what these two lookups say.

The `rear-nonsticky' half is the load-bearing one: without it the prompt
inherits read-only from the separator and the buffer cannot be typed in
at all."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (let ((marker-pos (1- (marker-position cmacs-ai-harness--prompt-marker))))
      (should (get-text-property marker-pos 'read-only))
      (should (get-text-property marker-pos 'rear-nonsticky)))
    ;; Typing at the prompt works.
    (goto-char (point-max))
    (insert "typed")
    (should (equal (cmacs-ai-harness-prompt-string) "typed"))))

(ert-deftest cmacs-ai-harness-separator-cannot-be-edited-mid-run ()
  "`rear-nonsticky\' alone protects only the EDGES of a read-only run.

With `(read-only t rear-nonsticky t)\' Emacs decides inserted text would
join neither neighbouring interval and permits insertion in the middle
of the run -- so the prompt glyph could be typed into, and the
transcript blocks with it, while every edge test passed.  `front-sticky\'
is what closes it, and it has to coexist with `rear-nonsticky\' so the
prompt itself stays typable.

Repeated deliberately: a protection that works once is the other failure
mode in this area (see `cmacs-ai-harness--draw-prompt\')."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (let ((mid (- (marker-position cmacs-ai-harness--prompt-marker) 1)))
      (skip-unless (> mid (point-min)))
      (dolist (_ '(1 2 3))
        (goto-char mid)
        (should-error (insert "x") :type 'text-read-only)))
    ;; ... and the prompt right after it is still typable.
    (goto-char (point-max))
    (insert "typed")
    (should (equal (cmacs-ai-harness-prompt-string) "typed"))))

(ert-deftest cmacs-ai-harness-block-text-cannot-be-edited-mid-run ()
  "A transcript block is the library's, and is redrawn from ai-glib's
blocks on every change -- so an edit inside one is silently discarded
the next time it grows.  It has to be refused, in the middle and not
only at the ends."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (let ((start (cmacs-ai-harness--transcript-end)))
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char start)
          (insert "a block of transcript text\n\n")
          ;; The code's own property list, not a copy of it: a literal
          ;; here would assert how Emacs behaves rather than how the
          ;; harness marks its blocks, and would keep passing after
          ;; someone dropped `front-sticky' from the real one.
          (add-text-properties start (point)
                               cmacs-ai-harness--read-only-props)))
      (goto-char (+ start 5))
      (dolist (_ '(1 2))
        (should-error (insert "x") :type 'text-read-only)))))

(ert-deftest cmacs-ai-harness-is-not-a-special-mode ()
  "Deriving from `special-mode' makes the buffer untypable under Evil.

Two things follow from that derivation and both are wrong here: the
buffer becomes read-only, and Evil gives modes derived from
`special-mode' normal state -- so every letter meant for the prompt is a
motion or an operator instead.  The transcript is protected by a text
property, which covers exactly the part that needs it.

Asserted as the derivation rather than by simulating a keystroke,
because the failure only appears with Evil loaded and the suite runs
without it."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (should-not (provided-mode-derived-p 'cmacs-ai-harness-mode 'special-mode))
  (cmacs-ai-harness-tests--with-session
    (should-not buffer-read-only)))

(ert-deftest cmacs-ai-harness-opens-in-one-window ()
  "The harness takes the window rather than splitting it.

`pop-to-buffer' splits, which is wrong for a buffer you sit in front of
and work in -- and is what this did first."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (let ((before (length (window-list))))
    (cmacs-ai-harness-tests--with-session
      (should (= (length (window-list)) before))
      (should (eq (window-buffer (selected-window)) (current-buffer))))))

(ert-deftest cmacs-ai-harness-both-exports-are-reachable ()
  "Two export keys, two commands, and neither shadows the other.

`C-c C-E' is not a key.  Emacs cannot distinguish Control-Shift-letter
from Control-letter, so (kbd \"C-c C-E\") and (kbd \"C-c C-e\") are the
same sequence -- binding both meant the second `define-key' silently ate
the first and one of the two exports could not be invoked at all.  It
looked fine in the source, which is exactly why this asserts the
resolved commands rather than reading the `define-key' calls."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (let ((org (lookup-key cmacs-ai-harness-mode-map (kbd "C-c C-e")))
        (md  (lookup-key cmacs-ai-harness-mode-map (kbd "C-c E"))))
    (should (eq org 'cmacs-ai-harness-export-org))
    (should (eq md 'cmacs-ai-harness-export-markdown))
    (should-not (eq org md))))

(ert-deftest cmacs-ai-harness-blocks-land-above-the-separator ()
  "Transcript content goes above the prompt, never into it.

The reported symptom was every reply appearing on the prompt line, so
after two turns the first line read `> >'.  The cause: the transcript-end
marker was created at the empty buffer's only position and the separator
was then inserted at that same position.  Insertion type t means a marker
advances past text inserted at it, so it ended up on the far side of the
separator and every block was inserted into the prompt.

Reproduced by inserting at the marker directly, which needs no model --
what matters is where the position is, not what goes there."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (should (< (cmacs-ai-harness--transcript-end)
               (marker-position cmacs-ai-harness--prompt-marker)))
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char (cmacs-ai-harness--transcript-end))
        (insert "a block\n\n")))
    ;; Above the separator, so the prompt is still empty and still last.
    (should (equal (cmacs-ai-harness-prompt-string) ""))
    (should (string-prefix-p "a block" (buffer-substring-no-properties
                                        (point-min) (point-max))))
    ;; And the marker still points at the separator, ready for the next.
    (should (< (cmacs-ai-harness--transcript-end)
               (marker-position cmacs-ai-harness--prompt-marker)))
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char (cmacs-ai-harness--transcript-end))
        (insert "second block\n\n")))
    (should (equal (cmacs-ai-harness-prompt-string) ""))
    ;; Order preserved: the second block follows the first rather than
    ;; being wedged in front of it.
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (< (string-search "a block" text)
                 (string-search "second block" text))))))

(ert-deftest cmacs-ai-harness-kill-clears-the-prompt-when-idle ()
  "One key for cancel-or-clear, and idle means clear."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (cmacs-ai-harness-set-prompt "half a thought")
    (should-not (cmacs-ai-harness-busy-p cmacs-ai-harness--handle))
    (cmacs-ai-harness-kill)
    (should (equal (cmacs-ai-harness-prompt-string) ""))))

(ert-deftest cmacs-ai-harness-export-name-says-harness ()
  "The export file name mirrors a chat's, with `harness' in it.

The point of matching the chat format is that the two sort together in
one directory; the point of the word is telling them apart."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (let ((name (cmacs-ai-harness--default-export-name 'org)))
      (should (string-match-p "harness" name))
      (should (string-suffix-p ".org" name))
      ;; YYMMDD-HHMMSS-harness-PROVIDER.org
      (should (string-match-p "\\`[0-9]\\{6\\}-[0-9]\\{6\\}-harness-" name)))
    (should (string-suffix-p
             ".md" (cmacs-ai-harness--default-export-name 'markdown)))))

(ert-deftest cmacs-ai-harness-export-extension-comes-from-the-library ()
  "So an Org export and ai-tui's /export org cannot disagree."
  (skip-unless (fboundp 'cmacs-ai-harness-export-extension))
  (should (equal (cmacs-ai-harness-export-extension 'markdown) "md"))
  (should (equal (cmacs-ai-harness-export-extension 'org) "org"))
  (should (equal (cmacs-ai-harness-export-extension 'text) "txt"))
  (should-error (cmacs-ai-harness-export-extension 'mardkown)))

(ert-deftest cmacs-ai-harness-completion-range-comes-from-the-library ()
  "Not from a regexp here.

Recomputing the range in Elisp -- \"the word before point\" -- disagrees
the first time somebody completes @src/co, where the token has a slash
in it.  Asserting the range, not just the candidates, is what catches
that."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (let ((result (cmacs-ai-harness-complete cmacs-ai-harness--handle "/he" 3)))
      (should result)
      (pcase-let ((`(,start ,end ,candidates) result))
        ;; Byte offsets bounding "he", after the slash.
        (should (= start 1))
        (should (= end 3))
        (should (cl-find "help" candidates
                         :key #'car :test #'equal))))))

(ert-deftest cmacs-ai-harness-knows-the-builtin-commands ()
  "The built-ins are the library's, so /help can be answered here."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (let ((names (mapcar #'car (cmacs-ai-harness-commands
                                cmacs-ai-harness--handle))))
      (dolist (n '("help" "clear" "export" "cwd"))
        (should (member n names))))))

(ert-deftest cmacs-ai-harness-actions-are-scoped-to-the-mode ()
  "The Harness menu group costs nothing in any other buffer."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (skip-unless (fboundp 'cmacs-ai-register-action))
  (with-temp-buffer
    (should-not (cmacs-ai-harness--live-p)))
  (cmacs-ai-harness-tests--with-session
    (should (cmacs-ai-harness--live-p))))

(ert-deftest cmacs-ai-harness-freeing-twice-is-not-an-error ()
  "The kill-buffer hook and an explicit free must not fight."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (let ((h (cmacs-ai-harness-new 'ollama nil temporary-file-directory)))
    (should (cmacs-ai-harness-free h))
    (should-not (cmacs-ai-harness-free h))))

;;;; Tool wiring -------------------------------------------------------

(ert-deftest cmacs-ai-harness-http-provider-gets-tools ()
  "An HTTP-backed harness carries cmacs's tools, not none.

The defect this guards: `local-tools' defaults nil and nothing set it,
so the provider was sent no tools array at all.  An agent-tuned model
asked to inspect the filesystem then narrates a tool call in prose --
which is what it looks like from the buffer, and says nothing about
where the fault is."
  (skip-unless (fboundp 'cmacs-ai-harness-executor))
  (cmacs-ai-harness-tests--with-session
    (should-not (cmacs-ai-harness-cli-p cmacs-ai-harness--handle))
    (should (eq cmacs-ai-harness--tools 'local))
    (should (cmacs-ai-harness-local-tools-p cmacs-ai-harness--handle))
    (let ((names (cmacs-ai-tools-list
                  (cmacs-ai-harness-executor cmacs-ai-harness--handle))))
      ;; ai-glib's own built-ins ...
      (should (member "bash" names))
      ;; ... and cmacs's MCP surface on top of them.
      (should (seq-find (lambda (n) (string-prefix-p "project_" n)) names)))))

(ert-deftest cmacs-ai-harness-executor-handle-is-memoized ()
  "Asking twice returns one handle.

A fresh handle per call would register the MCP bridge's callbacks onto
the same executor again -- `ai_tool_executor_register_callback' does not
dedupe -- so the model would see every tool twice."
  (skip-unless (fboundp 'cmacs-ai-harness-executor))
  (cmacs-ai-harness-tests--with-session
    (should (= (cmacs-ai-harness-executor cmacs-ai-harness--handle)
               (cmacs-ai-harness-executor cmacs-ai-harness--handle)))))

(ert-deftest cmacs-ai-harness-does-not-expose-ai-tools-to-itself ()
  "The `ai_' recursion guard survives the harness path.

Without it an in-process session can call ai_prompt and drive itself."
  (skip-unless (fboundp 'cmacs-ai-harness-executor))
  (cmacs-ai-harness-tests--with-session
    (let ((names (cmacs-ai-tools-list
                  (cmacs-ai-harness-executor cmacs-ai-harness--handle))))
      (should-not (seq-find (lambda (n) (string-prefix-p "ai_" n)) names)))))

(ert-deftest cmacs-ai-harness-tools-can-be-turned-off ()
  "`cmacs-ai-harness-enable-tools' nil means no tools, and says so."
  (skip-unless (fboundp 'cmacs-ai-harness-executor))
  (let ((cmacs-ai-harness-enable-tools nil))
    (cmacs-ai-harness-tests--with-session
      (should-not cmacs-ai-harness--tools)
      (should-not (cmacs-ai-harness-local-tools-p cmacs-ai-harness--handle)))))

(ert-deftest cmacs-ai-harness-tools-builtin-is-reachable ()
  "/tools must not answer \"not available in this buffer\".

It is ai-glib's own builtin and fell through to the catch-all, so the
one command anybody would use to check whether tools are on denied they
existed."
  (skip-unless (fboundp 'cmacs-ai-harness-executor))
  (cmacs-ai-harness-tests--with-session
    (let (messages)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args)
                   (push (apply #'format fmt args) messages))))
        (cmacs-ai-harness--builtin "tools" nil))
      (should-not (seq-find (lambda (m)
                              (string-match-p "not available" m))
                            messages)))
    (should (get-buffer "*cmacs-ai-harness: tools*"))
    (kill-buffer "*cmacs-ai-harness: tools*")))

(ert-deftest cmacs-ai-harness-mode-line-reports-the-tool-surface ()
  "The mode line says which mechanism is in play.

A provider that silently took no tools is invisible from the transcript,
and a one-shot startup message is not enough for a buffer open for
hours."
  (skip-unless (fboundp 'cmacs-ai-harness-executor))
  (cmacs-ai-harness-tests--with-session
    (should (string-match-p "tools" (cmacs-ai-harness--mode-line)))))

;;;; The directory a harness starts in ---------------------------------

;; The provider half of this -- that the conversation pushes the directory
;; down to a CLI client, which is what actually decides the agent's $PWD --
;; is ai-glib's contract and is asserted there
;; (tests/test-conversation-input.c, /ai-glib/input/cwd-reaches-cli).  What
;; belongs here is which directory cmacs chooses.

(ert-deftest cmacs-ai-harness-default-directory-is-the-project-root ()
  "A harness opened inside a project runs at its root, not at point.

An agent's directory is not cosmetic: CLAUDE.md, .claude and every
relative path a tool touches resolve against it, so a harness opened
from a file three levels down must not start three levels down."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (let* ((root (file-name-as-directory
                (expand-file-name (make-temp-name "harness-root")
                                  temporary-file-directory)))
         (deep (expand-file-name "a/b/" root)))
    (make-directory deep t)
    (unwind-protect
        (let ((default-directory deep))
          (cl-letf (((symbol-function 'project-current)
                     (lambda (&rest _) (list 'transient root)))
                    ((symbol-function 'project-root)
                     (lambda (p) (nth 1 p))))
            (should (equal (file-name-as-directory
                            (cmacs-ai-harness--default-directory))
                           root))))
      (delete-directory root t))))

(ert-deftest cmacs-ai-harness-default-directory-falls-back ()
  "Outside a project the directory is where you are, not an error."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (let ((default-directory temporary-file-directory))
    (cl-letf (((symbol-function 'project-current) (lambda (&rest _) nil))
              ((symbol-function 'vc-root-dir) (lambda (&rest _) nil)))
      (should (equal (file-name-as-directory
                      (cmacs-ai-harness--default-directory))
                     (file-name-as-directory
                      (expand-file-name temporary-file-directory)))))))

(ert-deftest cmacs-ai-harness-explicit-directory-beats-the-default ()
  "\\[cmacs-ai-harness-with-provider-in-directory] is not a suggestion."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (should (equal (file-name-as-directory
                    (cmacs-ai-harness-working-directory
                     cmacs-ai-harness--handle))
                   (file-name-as-directory
                    (expand-file-name temporary-file-directory))))))

;;;; Transcript region bookkeeping ------------------------------------

;; These drive `cmacs-ai-harness--insert-block' and `--replace-block'
;; with the renderer stubbed, because the thing under test is the marker
;; arithmetic and not the library: reaching a real block would need a
;; model to answer, and the defect these guard against is invisible until
;; a *second* block exists.

(defmacro cmacs-ai-harness-tests--with-stub-blocks (table &rest body)
  "Run BODY with `cmacs-ai-harness-block-render' answering from TABLE.
TABLE maps a block id to the text that block renders to.

The stub takes WIDTH even though `cmacs-ai-harness--insert-block' omits
it.  Natively compiled code calls a subr at its full arity, filling the
optionals with nil, so the replacement is handed three arguments here and
two when the same code runs interpreted.  A two-argument stub passes a
direct \\[ert] run and fails under `make check-cmacs'."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'cmacs-ai-harness-block-render)
              (lambda (_handle id &optional _width)
                (cons (gethash id ,table) nil))))
     ,@body))

(defun cmacs-ai-harness-tests--region-text (id)
  "Buffer text of block ID's recorded region."
  (let ((r (gethash id cmacs-ai-harness--regions)))
    (buffer-substring-no-properties (car r) (cdr r))))

(defun cmacs-ai-harness-tests--draw (table ids)
  "Insert each of IDS at the transcript end, rendering from TABLE."
  (cmacs-ai-harness-tests--with-stub-blocks table
    (let ((inhibit-read-only t))
      (save-excursion
        (dolist (id ids)
          (goto-char (cmacs-ai-harness--transcript-end))
          (cmacs-ai-harness--insert-block id))))))

(ert-deftest cmacs-ai-harness-block-regions-do-not-swallow-their-successors ()
  "Each block's recorded region is that block and nothing after it.

The end marker used to be insertion type t, and the next block is
inserted at exactly that position, so every block's region grew to cover
the whole rest of the transcript.  Nothing visible broke until something
re-rendered a block, at which point `--replace-block' deleted every later
block with it -- so assert the regions, not just the buffer."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (let ((table (make-hash-table :test 'eql)))
      (puthash 1 "AAAA" table)
      (puthash 2 "BBBB" table)
      (puthash 3 "CCCC" table)
      (cmacs-ai-harness-tests--draw table '(1 2 3))
      (should (equal (cmacs-ai-harness-tests--region-text 1) "AAAA\n\n"))
      (should (equal (cmacs-ai-harness-tests--region-text 2) "BBBB\n\n"))
      (should (equal (cmacs-ai-harness-tests--region-text 3) "CCCC\n\n")))))

(ert-deftest cmacs-ai-harness-regrowing-a-block-leaves-its-neighbours ()
  "A streaming block growing must not disturb the blocks around it.

This is the failure the user sees: the reply grows, and the block below
it disappears from the buffer.  The start marker has to be insertion type
t for a later block to survive an earlier one being replaced -- fixing
only the end marker keeps the buffer intact but leaves the later block's
region pointing at its predecessor, which breaks the next re-render and
`cmacs-ai-harness-copy-block' with it."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (cmacs-ai-harness-tests--with-session
    (let ((table (make-hash-table :test 'eql)))
      (puthash 1 "AAAA" table)
      (puthash 2 "BBBB" table)
      (puthash 3 "CCCC" table)
      (cmacs-ai-harness-tests--draw table '(1 2 3))
      ;; Block 2 streams in more text and is re-rendered in place.
      (puthash 2 "BBBBBBBB" table)
      (cmacs-ai-harness-tests--with-stub-blocks table
        (let ((inhibit-read-only t))
          (cmacs-ai-harness--replace-block 2)))
      ;; The buffer kept every block ...
      (should (string-match-p "AAAA" (buffer-string)))
      (should (string-match-p "BBBBBBBB" (buffer-string)))
      (should (string-match-p "CCCC" (buffer-string)))
      ;; ... and each region still names exactly its own block.
      (should (equal (cmacs-ai-harness-tests--region-text 1) "AAAA\n\n"))
      (should (equal (cmacs-ai-harness-tests--region-text 2) "BBBBBBBB\n\n"))
      (should (equal (cmacs-ai-harness-tests--region-text 3) "CCCC\n\n")))))


(ert-deftest cmacs-ai-harness-provisions-without-the-brigade-preloaded ()
  "A CLI agent gets its MCP config even if nothing loaded the brigade.

`cmacs-ai' cannot `require\=' `cmacs-brigade-host\=' at top level -- the
brigade requires cmacs-ai -- so the wiring guarded on `fboundp\='.  That
made tool provisioning depend on whether something else had happened to
pull the brigade in first: a dashboard, a timer, an earlier chat.  The
same provider got tools in one session and none in the next, and the
failure message blamed a build flag for a feature that was compiled in
all along.

Run in a subprocess that loads only `cmacs-ai-harness\=', because load
order cannot be tested inside a process where the suite has already
loaded everything."
  (skip-unless (fboundp 'cmacs-ai-harness-cli-p))
  (skip-unless (file-executable-p (expand-file-name invocation-name
                                                    invocation-directory)))
  (let* ((script (make-temp-file "cmacs-harness-loadorder" nil ".el"))
         (emacs (expand-file-name invocation-name invocation-directory))
         (lisp (expand-file-name "lisp" source-directory))
         out)
    (unwind-protect
        (progn
          (with-temp-file script
            (insert "(require 'cmacs-ai-harness)
"
                    "(cmacs-mcp-start)
"
                    "(let ((b (cmacs-ai-harness--start 'grok-build nil"
                    " temporary-file-directory)))
"
                    "  (with-current-buffer b
"
                    "    (princ (format \"TOOLS=%S\" cmacs-ai-harness--tools)))
"
                    "  (kill-buffer b))
"))
          (setq out (with-output-to-string
                      (call-process emacs nil standard-output nil
                                    "-Q" "--batch" "-L" lisp "-l" script)))
          ;; `mcp' means the CLI provisioning ran.  nil is the defect.
          (should (string-match-p "TOOLS=mcp" out)))
      (delete-file script))))

;;;; Session control -------------------------------------------------
;;
;; These arrived with ai-glib's mid-flight provider switching.  The point
;; of testing them here rather than trusting the library is that the
;; hazards are on THIS side of the bridge: a switch that leaves the tool
;; wiring pointing at the old provider's kind, and a reset that empties
;; the buffer while the wrapped CLI happily keeps resuming its own
;; session.  Neither is visible from ai-glib's own tests.

(ert-deftest cmacs-ai-harness-test-session-control-commands-exist ()
  "The session-control surface is commands and keys, not a panel.
An Emacs buffer already has better versions of ai-tui's chrome; what has
to exist here is the capability underneath it."
  (skip-unless (fboundp 'cmacs-ai-harness-set-provider))
  (dolist (c '(cmacs-ai-harness-switch-provider
               cmacs-ai-harness-reset-session
               cmacs-ai-harness-usage
               cmacs-ai-harness-show-native-session
               cmacs-ai-harness-show-carried-context))
    (should (commandp c)))
  (dolist (pair '(("C-c C-p" . cmacs-ai-harness-switch-provider)
                  ("C-c C-r" . cmacs-ai-harness-reset-session)
                  ("C-c C-u" . cmacs-ai-harness-usage)
                  ("C-c C-n" . cmacs-ai-harness-show-native-session)))
    (should (eq (lookup-key cmacs-ai-harness-mode-map (kbd (car pair)))
                (cdr pair)))))

(ert-deftest cmacs-ai-harness-test-syntax-roles-have-faces ()
  "ai-glib's six syntax roles map onto Emacs's own font-lock faces.
A role with no face renders unstyled, which is not a crash and is
exactly why it would go unnoticed: the tool preview simply comes out as
one colour."
  (skip-unless (fboundp 'cmacs-ai-harness--face-for))
  (dolist (tag '("syntax-keyword" "syntax-string" "syntax-comment"
                 "syntax-number" "syntax-type" "syntax-function"))
    (should (facep (cmacs-ai-harness--face-for tag))))
  ;; Still nil for a role that carries no meaning, rather than a face
  ;; that inherits from nothing.
  (should-not (cmacs-ai-harness--face-for "default")))

(ert-deftest cmacs-ai-harness-test-native-context-settings-applied ()
  "A new session carries the customized native-context settings."
  (skip-unless (fboundp 'cmacs-ai-harness-import-native-context-p))
  (let ((cmacs-ai-harness-import-native-context t)
        (cmacs-ai-harness-native-context-limit 4096))
    (cmacs-ai-harness-tests--with-session
      (should (cmacs-ai-harness-import-native-context-p
               cmacs-ai-harness--handle))
      (should (= 4096 (cmacs-ai-harness-native-context-limit
                       cmacs-ai-harness--handle)))))
  (let ((cmacs-ai-harness-import-native-context nil)
        (cmacs-ai-harness-native-context-limit 4096))
    (cmacs-ai-harness-tests--with-session
      (should-not (cmacs-ai-harness-import-native-context-p
                   cmacs-ai-harness--handle)))))

(ert-deftest cmacs-ai-harness-test-switch-provider-keeps-the-session ()
  "Switching provider continues the conversation rather than replacing it.
The handle, the buffer and the working directory all survive; only who
answers the next turn changes."
  (skip-unless (fboundp 'cmacs-ai-harness-set-provider))
  (cmacs-ai-harness-tests--with-session
    (let ((handle cmacs-ai-harness--handle)
          (dir (cmacs-ai-harness-working-directory cmacs-ai-harness--handle)))
      (cmacs-ai-harness-set-provider handle 'claude-code)
      (should (eq handle cmacs-ai-harness--handle))
      (should (cmacs-ai-harness-cli-p handle))
      (should (equal dir (cmacs-ai-harness-working-directory handle)))
      ;; And back, to prove the move is not one-way.
      (cmacs-ai-harness-set-provider handle 'ollama)
      (should-not (cmacs-ai-harness-cli-p handle)))))

(ert-deftest cmacs-ai-harness-test-reset-keeps-provider-and-directory ()
  "A reset is a new session on the SAME provider, not a new provider."
  (skip-unless (fboundp 'cmacs-ai-harness-reset))
  (cmacs-ai-harness-tests--with-session
    (let* ((handle cmacs-ai-harness--handle)
           (provider (cmacs-ai-harness-provider-name handle))
           (dir (cmacs-ai-harness-working-directory handle)))
      (should (cmacs-ai-harness-reset handle))
      (should (equal provider (cmacs-ai-harness-provider-name handle)))
      (should (equal dir (cmacs-ai-harness-working-directory handle)))
      (should (= 0 (cmacs-ai-harness-block-count handle)))
      ;; The session still works afterwards -- the signals were re-attached.
      ;; Without that the buffer goes quiet on the next turn and nothing
      ;; says why.
      (should-not (cmacs-ai-harness-busy-p handle)))))

(ert-deftest cmacs-ai-harness-test-native-session-is-nil-for-non-cli ()
  "An HTTP provider has no private transcript, and that is not an error."
  (skip-unless (fboundp 'cmacs-ai-harness-native-session))
  (cmacs-ai-harness-tests--with-session
    (should-not (cmacs-ai-harness-native-session cmacs-ai-harness--handle))
    (should-not (cmacs-ai-harness-native-context
                 cmacs-ai-harness--handle nil))
    (should-not (cmacs-ai-harness-carried-context
                 cmacs-ai-harness--handle))))

(ert-deftest cmacs-ai-harness-test-usage-needs-a-cli ()
  "Usage reports are a CLI feature and say so rather than hanging."
  (skip-unless (fboundp 'cmacs-ai-harness-report-async))
  (cmacs-ai-harness-tests--with-session
    (should-error (cmacs-ai-harness-report-async
                   cmacs-ai-harness--handle 'usage nil))))

(ert-deftest cmacs-ai-harness-test-report-kind-is-checked ()
  "A misspelled report kind is refused, not silently treated as usage."
  (skip-unless (fboundp 'cmacs-ai-harness-report-async))
  (cmacs-ai-harness-tests--with-session
    (cmacs-ai-harness-set-provider cmacs-ai-harness--handle 'codex-cli)
    (should-error (cmacs-ai-harness-report-async
                   cmacs-ai-harness--handle 'usege nil))))

(ert-deftest cmacs-ai-harness-test-codex-is-a-first-class-provider ()
  "codex-cli builds, reports itself as a CLI, and both spellings work.
The provider table is shared by client, stream, config and harness; a
provider that resolves in one and not another is the failure this
guards, and it has happened before."
  (skip-unless (fboundp 'cmacs-ai-harness-new))
  (dolist (sym '(codex-cli codex))
    (let ((h (cmacs-ai-harness-new sym nil temporary-file-directory)))
      (unwind-protect
          (progn
            (should (cmacs-ai-harness-cli-p h))
            (should (stringp (cmacs-ai-harness-provider-name h)))
            (should (string-match-p "odex" (cmacs-ai-harness-provider-name h))))
        (cmacs-ai-harness-free h))))
  (should (memq 'codex-cli (cmacs-ai-providers))))

(ert-deftest cmacs-ai-harness-test-process-timeout-is-settable ()
  "A CLI run's deadline is reachable, settable, and 0 removes it.
ai-glib has no deadline by default; one set here must take."
  (skip-unless (fboundp 'cmacs-ai-harness-set-process-timeout))
  (let ((h (cmacs-ai-harness-new 'codex-cli nil temporary-file-directory)))
    (unwind-protect
        (progn
          ;; The library default, which is what cmacs inherits: no
          ;; deadline (ai-glib dropped its 30-minute one, 4219b4e).
          (should (= 0 (cmacs-ai-harness-process-timeout h)))
          (cmacs-ai-harness-set-process-timeout h 0)
          (should (= 0 (cmacs-ai-harness-process-timeout h)))
          (cmacs-ai-harness-set-process-timeout h 5000)
          (should (= 5000 (cmacs-ai-harness-process-timeout h))))
      (cmacs-ai-harness-free h)))
  ;; An HTTP provider has no subprocess, and says so rather than
  ;; pretending to have set something.
  (cmacs-ai-harness-tests--with-session
    (should-error (cmacs-ai-harness-process-timeout cmacs-ai-harness--handle))))

(ert-deftest cmacs-ai-harness-test-background-wait-is-settable ()
  "How long a CLI may run past its answer is reachable and settable.
ai-glib waits 30 minutes by default; 0 waits as long as the CLI runs."
  (skip-unless (fboundp 'cmacs-ai-harness-set-background-wait))
  (let ((h (cmacs-ai-harness-new 'codex-cli nil temporary-file-directory)))
    (unwind-protect
        (progn
          (should (= 1800000 (cmacs-ai-harness-background-wait h)))
          (cmacs-ai-harness-set-background-wait h 0)
          (should (= 0 (cmacs-ai-harness-background-wait h)))
          (cmacs-ai-harness-set-background-wait h 5000)
          (should (= 5000 (cmacs-ai-harness-background-wait h))))
      (cmacs-ai-harness-free h)))
  ;; An HTTP provider has no subprocess, and says so rather than
  ;; pretending to have set something.
  (cmacs-ai-harness-tests--with-session
    (should-error (cmacs-ai-harness-background-wait cmacs-ai-harness--handle))))

(ert-deftest cmacs-ai-harness-test-every-cli-provider-gets-tools ()
  "Every CLI provider ends up with tools, by whatever route it takes.

Two bugs hid behind the fact that only ONE CLI provider was ever tested
end to end.  The provision call site converted its environment plist to
pairs for the literal format `grok\\=', so codex -- which reuses the grok
emitter -- died with `wrong-type-argument: listp,
:CMACS_BRIGADE_SOCKET\\='.  Behind that sat a second: codex reads
CODEX_HOME/config.toml and has no flag naming another file, so ai-glib's
client declares no config endpoint and the harness has to deliver an
overlay home instead.

Run in a subprocess per provider because provisioning writes real files
and mints real credentials, and a half-provisioned session leaking into
the next test would be worse than the bug."
  (skip-unless (fboundp 'cmacs-ai-harness-cli-p))
  (skip-unless (file-executable-p (expand-file-name invocation-name
                                                    invocation-directory)))
  (let* ((emacs (expand-file-name invocation-name invocation-directory))
         (lisp (expand-file-name "lisp" source-directory)))
    (dolist (provider '(codex-cli grok-build claude-code opencode))
      (let ((script (make-temp-file "cmacs-harness-tools" nil ".el"))
            out)
        (unwind-protect
            (progn
              (with-temp-file script
                (insert (format "%S\n" '(require 'cmacs-ai-harness))
                        (format "%S\n" '(cmacs-mcp-start))
                        (format "%S\n"
                                `(let ((b (cmacs-ai-harness--start
                                           ',provider nil
                                           temporary-file-directory)))
                                   (with-current-buffer b
                                     (princ (format "TOOLS=%S"
                                                    cmacs-ai-harness--tools)))
                                   (kill-buffer b)))))
              (setq out (with-output-to-string
                          (call-process emacs nil standard-output nil
                                        "-Q" "--batch" "-L" lisp "-l" script)))
              ;; `mcp' means it got them.  nil is the defect, and so is a
              ;; backtrace: the plist bug signalled rather than degrading.
              (should (string-match-p "TOOLS=mcp" out)))
          (delete-file script))))))

;;;; Fork, turn suffix and cgroup, against a stand-in claude ---------
;;
;; A shell script plays claude: it records its argv and stdin, reads no
;; longer than a second of silence (the harness leaves claude's stdin
;; open for steering), and answers in stream-json with a session id --
;; `sess-fork' when it was asked to fork, `sess-1' otherwise.  It runs in
;; a child Emacs, because CLAUDE_CODE_PATH is read from the C
;; environment, which `setenv' in this one does not change.

(defconst cmacs-ai-harness-tests--stub-claude
  "#!/bin/bash
printf '%s\\n' \"$@\" >> \"$STUB_DIR/argv\"
printf -- '--END--\\n' >> \"$STUB_DIR/argv\"
while IFS= read -r -t 1 line; do printf '%s\\n' \"$line\" >> \"$STUB_DIR/stdin\"; done
sid=sess-1
for a in \"$@\"; do [[ $a == --fork-session ]] && sid=sess-fork; done
printf '{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"%s\"}\\n' \"$sid\"
printf '{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}\\n'
printf '{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"hi\",\"stop_reason\":\"end_turn\",\"num_turns\":1,\"session_id\":\"%s\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}\\n' \"$sid\"
"
  "A claude that answers once, saying whether it was asked to fork.")

(defconst cmacs-ai-harness-tests--fork-script
  '(progn
     (require 'cmacs-ai-harness)
     (defun stub-wait (pred)
       (let ((n 0))
         (while (and (< n 600) (not (funcall pred)))
           (accept-process-output nil 0.05)
           (setq n (1+ n)))
         (funcall pred)))
     (let* ((dir (getenv "STUB_DIR"))
            (cmacs-ai-cli-turn-suffix "\n\nZZ-SUFFIX-ZZ")
            (cmacs-ai-cli-cgroup (expand-file-name "not-a-cgroup" dir))
            (h (progn (make-directory cmacs-ai-cli-cgroup t)
                      (cmacs-ai-harness-new 'claude-code nil dir)))
            (out nil))
       (push (cons :cgroup (cmacs-ai-harness-cgroup h)) out)
       (push (cons :suffix (cmacs-ai-harness-turn-suffix h)) out)
       (push (cons :fork-before (condition-case e (progn (cmacs-ai-harness-fork h) 'forked)
                                  (user-error (car e))))
             out)
       (cmacs-ai-harness-send-input h "first")
       (push (cons :first (stub-wait (lambda () (and (cmacs-ai-harness-session-id h)
                                                     (not (cmacs-ai-harness-busy-p h))))))
             out)
       (push (cons :parent-id (cmacs-ai-harness-session-id h)) out)
       (let ((b (cmacs-ai-harness-fork h)))
         (push (cons :pending (cmacs-ai-harness-fork-pending-p b)) out)
         (push (cons :branch-id-before (cmacs-ai-harness-session-id b)) out)
         (push (cons :branch-suffix (cmacs-ai-harness-turn-suffix b)) out)
         (cmacs-ai-harness-send-input b "second")
         (push (cons :second (stub-wait (lambda () (and (not (cmacs-ai-harness-fork-pending-p b))
                                                        (not (cmacs-ai-harness-busy-p b))))))
               out)
         (push (cons :branch-id (cmacs-ai-harness-session-id b)) out)
         (push (cons :parent-id-after (cmacs-ai-harness-session-id h)) out)
         (cmacs-ai-harness-free b))
       (cmacs-ai-harness-free h)
       (princ (format "RESULT=%S\n" out))))
  "What the child Emacs does: one turn, a fork, one turn on the fork.")

(ert-deftest cmacs-ai-harness-test-fork-continues-a-copy ()
  "A fork's first turn resumes the parent's CLI session with --fork-session.

The parent keeps its id, the branch ends up with the copy's id and its
one-shot flag cleared, the turn suffix reaches the prompt, and a cgroup
ai-glib refuses leaves the session working without one."
  (skip-unless (fboundp 'cmacs-ai-harness-fork))
  (skip-unless (file-executable-p (expand-file-name invocation-name
                                                    invocation-directory)))
  (skip-unless (executable-find "bash"))
  (let* ((emacs (expand-file-name invocation-name invocation-directory))
         (lisp (expand-file-name "lisp" source-directory))
         (dir (make-temp-file "cmacs-harness-fork" t))
         (stub (expand-file-name "claude" dir))
         (script (expand-file-name "run.el" dir))
         (process-environment
          (append (list (concat "CLAUDE_CODE_PATH=" stub)
                        (concat "STUB_DIR=" dir))
                  process-environment))
         out result)
    (unwind-protect
        (progn
          (with-temp-file stub (insert cmacs-ai-harness-tests--stub-claude))
          (set-file-modes stub #o700)
          (with-temp-file script
            (insert ";;; -*- lexical-binding: nil; -*-\n"
                    (format "%S\n" cmacs-ai-harness-tests--fork-script)))
          (setq out (with-output-to-string
                      (call-process emacs nil standard-output nil
                                    "-Q" "--batch" "-L" lisp "-l" script)))
          ;; Read, not matched to the end of a line: the suffix holds
          ;; newlines.
          (should (string-match "RESULT=" out))
          (setq result (car (read-from-string out (match-end 0))))
          (let ((argv (with-temp-buffer
                        (insert-file-contents (expand-file-name "argv" dir))
                        (split-string (buffer-string) "--END--\n" t)))
                (stdin (with-temp-buffer
                         (when (file-exists-p (expand-file-name "stdin" dir))
                           (insert-file-contents (expand-file-name "stdin" dir)))
                         (buffer-string))))
            ;; The refused cgroup and the suffix.
            (should-not (alist-get :cgroup result))
            (should (equal "\n\nZZ-SUFFIX-ZZ" (alist-get :suffix result)))
            (should (or (string-search "ZZ-SUFFIX-ZZ" stdin)
                        (string-search "ZZ-SUFFIX-ZZ" (car argv))))
            ;; Nothing to fork before the first answer.
            (should (eq 'user-error (alist-get :fork-before result)))
            (should (alist-get :first result))
            (should (equal "sess-1" (alist-get :parent-id result)))
            ;; The branch: armed, then the copy.
            (should (alist-get :pending result))
            (should (equal "sess-1" (alist-get :branch-id-before result)))
            (should (equal "\n\nZZ-SUFFIX-ZZ" (alist-get :branch-suffix result)))
            (should (alist-get :second result))
            (should (equal "sess-fork" (alist-get :branch-id result)))
            (should (equal "sess-1" (alist-get :parent-id-after result)))
            ;; Exactly the second run asked to fork, resuming sess-1.
            (should (= 2 (length argv)))
            (should-not (string-search "--fork-session" (nth 0 argv)))
            (should (string-search "--fork-session" (nth 1 argv)))
            (should (string-search "sess-1" (nth 1 argv)))))
      (delete-directory dir t))))

(ert-deftest cmacs-ai-harness-test-fork-refuses-what-cannot-fork ()
  "An HTTP session and a CLI that cannot fork are `user-error's."
  (skip-unless (fboundp 'cmacs-ai-harness-fork))
  (cmacs-ai-harness-tests--with-session
    (should-not (cmacs-ai-harness-supports-fork-p cmacs-ai-harness--handle))
    (should-not (cmacs-ai-harness-session-id cmacs-ai-harness--handle))
    (should-error (cmacs-ai-harness-fork cmacs-ai-harness--handle)
                  :type 'user-error)
    (should-error (cmacs-ai-harness-fork-session) :type 'user-error))
  (let ((h (cmacs-ai-harness-new 'codex-cli nil temporary-file-directory)))
    (unwind-protect
        (progn
          (should-not (cmacs-ai-harness-supports-fork-p h))
          (should-error (cmacs-ai-harness-fork h) :type 'user-error))
      (cmacs-ai-harness-free h)))
  (let ((h (cmacs-ai-harness-new 'claude-code nil temporary-file-directory)))
    (unwind-protect
        (progn
          (should (cmacs-ai-harness-supports-fork-p h))
          ;; Supported, but nothing said yet.
          (should-error (cmacs-ai-harness-fork h) :type 'user-error))
      (cmacs-ai-harness-free h))))

(ert-deftest cmacs-ai-harness-test-turn-suffix-is-settable ()
  "The harness's turn suffix: settable, nil restores, HTTP refuses."
  (skip-unless (fboundp 'cmacs-ai-harness-set-turn-suffix))
  (let ((h (cmacs-ai-harness-new 'claude-code nil temporary-file-directory)))
    (unwind-protect
        (let ((default (cmacs-ai-harness-turn-suffix h)))
          (should (string-prefix-p "\n\nIMPORTANT:" default))
          (cmacs-ai-harness-set-turn-suffix h "")
          (should (equal "" (cmacs-ai-harness-turn-suffix h)))
          (cmacs-ai-harness-set-turn-suffix h nil)
          (should (equal default (cmacs-ai-harness-turn-suffix h))))
      (cmacs-ai-harness-free h)))
  (cmacs-ai-harness-tests--with-session
    (should-not (cmacs-ai-harness-turn-suffix cmacs-ai-harness--handle))
    (should-error (cmacs-ai-harness-set-turn-suffix cmacs-ai-harness--handle "x"))))

(ert-deftest cmacs-ai-harness-test-fork-command-is-bound ()
  "The fork command is a command, on C-c C-f in a harness buffer."
  (skip-unless (fboundp 'cmacs-ai-harness-fork-session))
  (should (commandp 'cmacs-ai-harness-fork-session))
  (should (eq 'cmacs-ai-harness-fork-session
              (keymap-lookup cmacs-ai-harness-mode-map "C-c C-f"))))

;;;; Credentials and sessions that are given back

(ert-deftest cmacs-ai-harness-default-provider-is-known-by-its-symbol ()
  "A session on the configured default gets that provider's MCP dialect."
  (skip-unless (and (fboundp 'cmacs-ai-harness-new)
                    (require 'cmacs-brigade-host nil 'noerror)))
  (let ((was (cmacs-ai-config-default-provider))
        (cmacs-ai-harness-provider nil)
        (format nil))
    (unwind-protect
        (cl-letf (((symbol-function 'cmacs-brigade-host-provision)
                   (lambda (_id _allow &rest keys)
                     (setq format (plist-get keys :format)) nil)))
          (cmacs-ai-config-set-default-provider 'opencode)
          (let ((buf (save-window-excursion
                       (cmacs-ai-harness--start nil nil
                                                temporary-file-directory))))
            (should (eq 'opencode format))
            (kill-buffer buf)))
      (cmacs-ai-config-set-default-provider was))))

(ert-deftest cmacs-ai-harness-renamed-buffer-revokes-its-own-credential ()
  "The MCP credential revoked is the one made, whatever the name is now."
  (skip-unless (fboundp 'cmacs-ai-harness--wire-cli-tools))
  (require 'cmacs-brigade-host nil t)
  (skip-unless (fboundp 'cmacs-brigade-host-provision))
  (let ((made nil) (revoked nil))
    (cl-letf (((symbol-function 'cmacs-brigade-host-format-for-provider)
               (lambda (&rest _) 'claude))
              ((symbol-function 'cmacs-brigade-host-endpoint-kind)
               (lambda (&rest _) "claude"))
              ((symbol-function 'cmacs-brigade-host-provision)
               (lambda (id &rest _) (push id made) (list :path "/x")))
              ((symbol-function 'cmacs-brigade-host-revoke)
               (lambda (id) (push id revoked)))
              ((symbol-function 'cmacs-ai-harness-set-mcp-config)
               (lambda (&rest _) t)))
      (with-temp-buffer
        (rename-buffer "harness-a" t)
        (cmacs-ai-harness--wire-cli-tools)
        (rename-buffer "harness-b" t)
        (cmacs-ai-harness--revoke-cli-tools)
        (should (equal made revoked))
        ;; The old name, used again, is another credential.
        (rename-buffer "harness-a" t)
        (cmacs-ai-harness--wire-cli-tools)
        (should-not (equal (car made) (cadr made)))))))

(ert-deftest cmacs-ai-harness-generate-frees-its-session ()
  "Writing a prompt gives its client and session back, however it ends."
  (skip-unless (fboundp 'cmacs-ai-harness--generate))
  (dolist (payload '((:end :text "a prompt") (:error "no")))
    (let ((freed nil))
      (cl-letf (((symbol-function 'cmacs-ai--ensure) #'ignore)
                ((symbol-function 'cmacs-ai-make-session)
                 (lambda (&rest _) '(1 . 2)))
                ((symbol-function 'cmacs-ai-free-session)
                 (lambda (pair) (push pair freed)))
                ((symbol-function 'cmacs-ai-harness--install-generated) #'ignore)
                ((symbol-function 'cmacs-ai-chat-stream)
                 (lambda (_s _p callback &rest _) (funcall callback payload))))
        (with-temp-buffer (cmacs-ai-harness--generate "s" "p")))
      (should (equal '((1 . 2)) freed)))))

(provide 'cmacs-ai-harness-tests)

;;; cmacs-ai-harness-tests.el ends here
