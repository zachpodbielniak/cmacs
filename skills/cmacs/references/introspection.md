# Introspection, hot-patching, org-ex, print, deixis

How to inspect and patch cmacs's own C layer, embed widgets and ink in Org, print into cmacs, and bind "this"/"that" to what is pointed at.

## cintrospect: C self-introspection (`--with-cmacs-cintrospect`, default-on)

- Reads the running binary's DWARF through libdw. Read-only and always safe.
- Phase 2 JIT-compiles C through libgccjit.
- Dashboard: `M-x cmacs-c-introspect` → `*cmacs-c-introspect*` (DEFUN, symbol, object and patch counts, with links).

| DEFUN (read, Tier 0) | Returns |
|---|---|
| `cmacs-c-list KIND &optional GLOB LIMIT` | KIND ∈ `symbol`/`defun`/`object` |
| `cmacs-c-symbol-info NAME`, `cmacs-c-type-info NAME` | plist (`:fields` for types) |
| `cmacs-c-function-source NAME` | `(file . line)` |
| `cmacs-c-addr-to-source ADDR`, `cmacs-c-source-to-addr FILE LINE` | location ↔ address |
| `cmacs-c-defun-info SYM` | plist incl. `:fn-addr` |
| `cmacs-c-list-defuns`, `cmacs-c-list-objects`, `cmacs-c-stack-trace &optional DEPTH` | lists of plists |
| `cmacs-c-compile SOURCE FUNC-NAME`, `cmacs-c-call HANDLE &rest ARGS`, `cmacs-c-handle-info`, `cmacs-c-handle-dispose` | JIT handles |

- Browsers: `cmacs-c-list-symbols`, `cmacs-c-list-defuns-buffer`, `cmacs-c-list-objects-buffer`, `cmacs-c-show-symbol`, `cmacs-c-show-type`, `cmacs-c-show-defun`, `cmacs-c-show-stack`.
- JIT REPL: `M-x cmacs-c-jit-repl`.
- JIT files go to a private `mkdtemp` directory (`cmacs-jit-XXXXXX`, mode 0700) under `$XDG_RUNTIME_DIR`. `cmacs-c-handle-dispose` removes them.
- MCP tools are published dotted; clients may show them as `cmacs_c_*`:
  - Read: `cmacs.c.list`, `cmacs.c.symbol_info`, `cmacs.c.type_info`, `cmacs.c.function_source` (arg `name`), `cmacs.c.defun_info` (arg `symbol`), `cmacs.c.addr_to_source` (arg `addr`), `cmacs.c.stack_trace` (arg `depth`).
  - `cmacs.c.compile_snippet` and `cmacs.c.call_handle` are still Phase 2 stubs over MCP and return `cmacs-cintrospect-not-implemented`.
- From bacon: `cmacsgi c type …`, `cmacsgi c stack`, and the other `cmacsgi c` subcommands.

```json
{"name": "cmacs.c.type_info", "arguments": {"name": "frame"}}
{"name": "cmacs.c.defun_info", "arguments": {"symbol": "gowl-focus-client"}}
{"name": "cmacs.c.list", "arguments": {"kind": "defun", "glob": "cmacs-lql-*", "limit": 50}}
```

Prefer these static reads over `eval` when answering "where is X defined" or "what does struct Y look like". They never run user code.

## cpatch: runtime C hot-patching (`--enable-cmacs-cpatch`, **off by default**)

- Phase 1 swaps `Lisp_Subr.function` pointers atomically: `cmacs-c-patch-defun SYM NEW-FN-ADDR`, `cmacs-c-unpatch-defun SYM`, `cmacs-c-patch-list`, `cmacs-c-unpatch-all` (panic button; returns the count restored).
- `cmacs-c-patch-function`, `cmacs-c-unpatch-function` and `cmacs-c-patch-diff` are Phase 3 stubs (trampoline detours) and signal.
- `M-x cmacs-c-list-patches-buffer` → `*cmacs-c-patches*`: `u` unpatches one row, `U` unpatches all.
- MCP `cmacs.c.patch_defun` (`symbol`, `addr`), `cmacs.c.unpatch_defun`, `cmacs.c.patch_log` and `cmacs.c.unpatch_all` are BLOCKED until the user sets `cmacs-mcp-cintrospect-enable-patching` to t.
  - They are in the brigade **privileged** set (`cmacs/ai-brigade/cmacs-brigade-allowlist.c`), along with `compile_snippet` and `call_handle`.
- Bacon: `cmacsgi c patch SYM FN-NAME`, `cmacsgi c unpatch SYM`, `cmacsgi c patches`, `cmacsgi c unpatch-all`. On a build without cpatch these print an informational line and exit 0.

Agent rules:
- Never set the enable variable yourself, and never patch on a user's live session or a `--gowl` session: a wrong arity is a SIGSEGV.
- Patches never survive a restart.
- Run `cmacs-c-unpatch-all` before saving buffers if anything looks off.

```elisp
;;; -*- lexical-binding: t; -*-
;; Demo only (wrong arity on purpose): retarget, observe, roll back.
(let* ((info (cmacs-c-defun-info 'emacs-version))
       (addr (plist-get info :fn-addr)))
  (cmacs-c-patch-defun 'current-time-string addr)
  (unwind-protect (message "%s" (current-time-string))
    (cmacs-c-unpatch-defun 'current-time-string)))
```

## org-ex: interactive Org widgets, and cmacs-ink

- Turn on with `#+ORGEX: t` in the file header, or `M-x cmacs-org-ex-mode`.
- Blocks are `#+BEGIN_WIDGET <subtype>` with `:key value` lines.
- Built-in subtypes include `slider`, `web`, `buffer`, `elisp`, `crispy`, `bacon`, `wayland` and `image`. GTK widgets are embedded through the `gtk-embed` xwidget (pgtk, GTK3).
- Common properties: `:width` (px or `%`), `:height` (px or `auto`), `:bind` (a `#+PROPERTY:` line), `:publish`/`:subscribe` (channels), `:direction`, `:reactive`, `:interval`, `:bridge` (JS bridge for `web`).
- **Evaluation policy.** `elisp` widgets and `#+ATTR_ORGEX: :eval t` src blocks are code that runs when the buffer is scanned.
  - `cmacs-org-ex-eval-policy` is `ask` (the default), `always` or `never`. `cmacs-org-ex-eval-trusted-directories` lists trusted trees.
  - A prompt that cannot be shown (batch, RPC with `inhibit-interaction`) counts as no. `M-x cmacs-org-ex-allow-eval` allows the current buffer afterwards.
  - Never switch the policy to `always` for the user.
- Custom types: `cmacs-org-ex-register-widget-type NAME FN`. FN gets `(props width height)` and returns an OrgExWidget, e.g. via `org-ex-widget-gtk-new`.
- **Ink.** `#+BEGIN_INK :id … :w 800 :h 400 :v 1` blocks store one `(s :t pen :c "#hex" :w W :p ((X Y P) …))` stroke per line, which diffs well in git.
  - `cmacs-org-ex-ink-edit` opens the GTK capture window (`C-RET` commit, `Esc` cancel, `C-z` undo).
  - Render commands: `cmacs-org-ex-ink-render-buffer`, `cmacs-org-ex-ink-toggle-render`.
  - Knobs: `cmacs-org-ex-ink-auto-render`, `cmacs-org-ex-ink-side-button-erases`. Requires SVG (librsvg).

```org
#+ORGEX: t
#+PROPERTY: brightness 128
#+BEGIN_WIDGET slider
:min 0
:max 255
:bind brightness
:width 50%
:height 60
#+END_WIDGET
```

## Print to cmacs (CUPS virtual printer)

- A CUPS backend writes jobs to `/tmp/cmacs-print-<uid>/` (mode 0700). `cmacs-print.el` watches that directory and runs `cmacs-print-import-pdf`.
- Each job becomes `<YYYYMMDD-HHMMSS>-<title>/` under `cmacs-print-target-dir`, containing `index.org` with page PNGs and/or `source.pdf`, per `cmacs-print-output-formats` (`(org pdf)`).
- Annotate the pages with `cmacs-ink-region-annotate`, org-remark or org-noter.

| Install | Command |
|---|---|
| Mutable host (sudo) | `just install-cmacs-printer`, then `make install-cmacs-print-watcher` (systemd --user drainer) |
| Immutable / no sudo | `just install-cmacs-printer-user` (per-user `ippeveprinter` service + mDNS) |
| Verify / remove | `lpstat -p cmacs`, `make check-cmacs-printer`, `just uninstall-cmacs-printer[-user]` |

- The installer touches the host system. Ask before running it, especially on Immutablue.
- Knobs: `cmacs-print-dpi`, `cmacs-print-max-pages`, `cmacs-print-auto-open`, `cmacs-print-watch-spool`, `cmacs-print-poll-interval`, `cmacs-print-spool-dir`, `cmacs-print-debug` (logs to `*cmacs-print-log*`).
- Drain by hand: `M-x cmacs-print-reprocess-inbox`, `(cmacs-print-drain-spool)`.

```elisp
;;; -*- lexical-binding: t; -*-
(setq cmacs-print-output-formats '(org)      ; images + org only
      cmacs-print-target-dir (expand-file-name "~/Documents/notes/00_inbox/print"))
(cmacs-print-import-pdf "/tmp/receipt.pdf" "Hardware store receipt")
```

## Deixis: "this", "that", "there" bound to what was pointed at

- `M-x cmacs-deixis-mode` (global) runs alongside `cmacs-voice-loop-mode`. There is no configure flag; the pointer ring comes with gowl.
- Each demonstrative binds to where the pointer (mouse, VR laser or tracked hand) rested while the word was spoken.
- Pipeline: `cmacs-deixis-filter` → `cmacs-deixis-resolve` → a local command, or `cmacs-deixis-unclaimed-functions` (questions), or an annotated utterance with an id-only legend for the model.
- Local commands: `move`, `close`, `focus`, `swap`, `open`. Destructive ones confirm first (`cmacs-deixis-confirm-destructive`).
- Define your own with `cmacs-deixis-define-command`. `cmacs-deixis-last-bindings` holds the last result.
- Tuning: `cmacs-deixis-latency-ms` (calibrate with `M-x cmacs-deixis-calibrate`), `cmacs-deixis-window-before-ms`/`-after-ms`, and `cmacs-deixis-words` (the vocabulary).
- Ask about a thing: `M-x cmacs-deixis-ask-at-pointer`. `cmacs-deixis-ask-register-menu` adds "Ask about this..." to the AI menu.
  - Follow-ups ("and that one?") work within `cmacs-deixis-ask-followup-seconds`.
  - `cmacs-deixis-ask-images` also sends a crop of the region when the model supports images.
- Privacy:
  - The pointer is sampled only while the loop listens, into in-memory rings, and never on a locked session.
  - Models see labels and ids, never buffer text.
  - OCR text and crops go through the redact rules, and an excluded window refuses the question.

```elisp
;;; -*- lexical-binding: t; -*-
(cmacs-deixis-define-command pin
    "\\`\\(?:pin\\|keep\\) <object>\\'" (that)
  "\"Pin that\": make the pointed window sticky."
  (unless (plist-get that :client)
    (user-error "That is not a desktop window"))
  (gowl-set-client-sticky (plist-get that :client) t))

(gowl-add-keybind "Super+Ctrl+q" 'custom "(cmacs-deixis-ask-at-pointer)"
                  "Ask about what the pointer is on")
```

## Read more

- doc_org/cmacs/cintrospect.org
- doc_org/cmacs/cpatch.org
- doc_org/cmacs/cmacsgi.org
- doc_org/cmacs/org-ex/org-ex.org
- doc_org/cmacs/print.org
- doc_org/cmacs/cmacs-deixis.org
- doc_org/cmacs/cmacs-deixis-ask.org
