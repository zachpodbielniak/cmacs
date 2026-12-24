# cmacs vs GNU Emacs

What cmacs adds on top of GNU Emacs, how it is wired in, and where each piece lives. Read before touching code or assuming upstream behaviour.

## The one-paragraph model

cmacs is GNU Emacs with GLib/GObject, a wlroots Wayland compositor (gowl), AI, an MCP server, a web browser (gsurf), a game engine (libregnum) and ~50 other subsystems compiled in as C primitives (DEFUNs). It does NOT replace the Emacs event loop: `cmacs/glib/cmacs-glib-loop.c` hooks Emacs's `pselect()` in `src/process.c` (`cmacs_glib_prepare` before, `cmacs_glib_dispatch` after), so every GLib source (D-Bus, MCP socket, timers, podomation, gowl) runs on Emacs's main thread inside the normal command loop.

## Invariants an agent must not break

| Invariant | Why |
|-----------|-----|
| `cmacs_glib_dispatch` clears `waiting_for_input` before dispatch, restores after | A Lisp error from a GLib callback otherwise hits `signal_or_quit` -> `Fatal error 6: Aborted` |
| `cmacs-glib-iteration` only when Emacs is not in input-wait | It bypasses that guard; on a Lisp thread it signals |
| C calls Lisp from a GLib callback through `cmacs_dispatch_safe_callN` | A `throw` across GLib's dispatch loop stops every GLib source until restart |
| A `Lisp_Object` held in GLib memory is `staticpro`'d or on the specpdl | Otherwise GC frees it under you |
| Never `-Wl,-z,muldefs` or `--allow-multiple-definition`; `src/Makefile.in` dedups vendored crispy/yaml-glib objects | Silent ABI mismatch, random crashes |
| Never `DEFSYM` a name another file already `DEFSYM`s | Creates a second interned symbol; `EQ` silently fails (`test/cmacs/cmacs-defsym-tests.el` guards) |
| Lisp never runs off the main thread (gowl dispatch thread, worker pools) | specpdl corruption -> SIGSEGV; defer to main thread |
| Under `--gowl`, compositor-touching DEFUNs take `cmacs_gowl_lock_scoped()` | The dispatch thread holds the same recursive mutex |

## Launch modes (all in `src/emacs.c`, each hunk marked `/* CMACS: ... */`)

| Flag | Gate | What it does |
|------|------|--------------|
| `--gowl` | `HAVE_CMACS_GOWL` | Start the embedded gowl compositor before GDK; Emacs renders inside its own WM. Nested in an existing Wayland session or as a seat session. `cmacs-gowl-mode` auto-enables after init (`gowl-early-started`). Help text also points at `emacsclient --gowl`. |
| `--lrg[=SPEC]` | `HAVE_CMACS_LRGTERM` | libregnum/raylib display backend (`output_lrg`). SPEC = `MODE[:ARRANGEMENT][:ENVIRONMENT]`, MODE `2d` (default), `3d`, `3dvr` (OpenXR headset), e.g. `--lrg=3d:per-window:workshop`. |
| `--bacon [-c CMD \| SCRIPT]` | `HAVE_CMACS_BACON` | Run the bacon shell, no editor (checked before any Emacs init). |
| `--crispy [SCRIPT [ARGS...] \| -i CODE \| -]` | `HAVE_CMACS_CRISPY` | Run crispy C code, no editor; bare = terminal C REPL. |
| `--calc [EXPR]` | `HAVE_CMACS_CALCULATOR` | Calculator REPL or one-shot; argv rewritten to `--batch --eval FORM` (Lisp VM must be up). |
| `--cmacs-lsp LANG` | `HAVE_CMACS_LSP` | In-binary LSP server over stdio (no Lisp VM); bare lists compiled-in servers (e.g. `gnucalc`). |
| `--mcp-relay` | `HAVE_CMACS_AI_BRIGADE` | stdio MCP bridge to this cmacs's socket, scoped to `CMACS_BRIGADE_ALLOW`; spawned by the brigade, never by hand. |

```bash
src/emacs --cmacs-lsp            # list compiled-in language servers
src/emacs --crispy -i 'g_print("hi\n");'
src/emacs --bacon -c 'echo hello'; echo $?
just run --lrg=3d:per-window:workshop
just gowl                        # nested --gowl at 1920x1200 with in-tree modules
```

## Feature flags: what is compiled in

`cmacs/core/cmacs-features.c` is ALWAYS linked (even with every cmacs feature off). For each `--with-cmacs-<name>` / `--enable-cmacs-<name>` it defines:

- `IS-CMACS-<NAME>` — `DEFVAR_BOOL`, `t` if compiled in, else `nil`; always bound.
- `is-cmacs-<name>` — lower-case alias of the same variable.
- an entry in `cmacs_feature_names[]`, returned by `(cmacs-compiled-features)`.

`lisp/cmacs/cmacs.el` layers on top:

- `(cmacs-feature-p 'gowl)` — compiled in AND (for video/audio/piper/libregnum/gnuseye/roamgraph/secondbrain/cad) available at runtime.
- `(cmacs-features)` — `cmacs-compiled-features` filtered through `cmacs-feature-p`.

Feature symbols (from `cmacs_feature_names[]`): glib gi crispy bacon gowl podomation libreclaw ai ai-brigade libregnum lrgterm lrgvr imgedit calculator lsp vidstudio transcode transcribe journal gnuseye roamgraph secondbrain office dbexplorer lql tallow libresearch clawtilla stickers spacemouse camera handtrack lrgscript cad screensaver org-ex mcp print video audio whisper piper sherpa gsurf gsurf-lrg emacsctl cintrospect cpatch.

```elisp
;;; -*- lexical-binding: t; -*-
;; Branch a config on a compiled-in feature without void-variable errors.
(when IS-CMACS-AI
  (global-set-key (kbd "C-c a a") #'cmacs-ai-chat)) ; cmacs-ai-call is a function, not a command

;; Runtime check that also verifies the GStreamer/GL side is usable.
(if (cmacs-feature-p 'video)
    (message "video OK; features: %S" (cmacs-compiled-features))
  (message "no video in this build"))
```

Gotcha: `gobject` is NOT a feature name (it ships with `glib`). Gate GObject code on `(fboundp 'gobject-new)`, never `(cmacs-feature-p 'gobject)` — that is always nil.

## Upstream touch-points (keep minimal; catalogue: `doc_org/cmacs/cmacs-upstream-changes.org`)

| File | cmacs hook |
|------|-----------|
| `src/process.c` | pselect hooks into the GLib loop |
| `src/pgtkterm.c` | paint hooks: video, libregnum, ink overlays |
| `src/emacs.c` | early `main()` entries (`--bacon`, `--crispy`, `--calc`, `--cmacs-lsp`, `--mcp-relay`, `--lrg`, `--gowl`), JSC GC-signal redirect off SIGUSR1, guarded `syms_of_cmacs_*` block incl. unconditional `syms_of_cmacs_features ()` |
| `src/lisp.h` | top-level `syms_of_cmacs_*` prototypes |
| `src/comp.c` | `F_RELOC_MAX_SIZE` 8192; stale `.eln` is an error, never a segfault |
| `src/Makefile.in` | linking; `CMACS_CORE_OBJ` always links `cmacs-features.o` |
| `lisp/startup.el` | after init.el: `(cmacs-config-load-all)` loads `init.bacon` / `init.c` |
| `test/Makefile.in` | `check-cmacs`, verify-fresh gate, byte compiler as `.elc` prereq (`## CMACS:`) |

Rule for new work: new features go in NEW files (`cmacs/<sub>/`, `lisp/cmacs/`); an upstream edit is a single guarded call into a `cmacs_*` function, commented `/* CMACS: ... */`.

## Where things live

| Path | Contents |
|------|----------|
| `cmacs/<subsystem>/` | C source per subsystem (glib, gobject, gi, gowl, mcp, dbus, ai, ai-brigade, lql, ...) |
| `cmacs/core/cmacs-features.c` | `IS-CMACS-*` flags, `cmacs-compiled-features` |
| `cmacs/api/` | `libcmacs-api.so` (transport + eval helpers for crispy/bacon/external C) |
| `lisp/cmacs/` | Elisp layer (hundreds of files); all public symbols prefixed `cmacs-` (gowl DEFUNs use `gowl-`, GI uses `gi-`/`gobject-`) |
| `test/cmacs/` | ERT suites, one per subsystem; rig in `cmacs-rig*.el` |
| `doc_org/cmacs/*.org` | primary docs (Org); `doc/cmacs/cmacs.texi` is the Info twin — update both |
| `deps/` | submodules: gowl, libregnum, crispy, bacon, podomation, mcp-glib, ai-glib, yaml-glib, orm-glib, libre-query-language, clawtilla, gsurf, sherpa-onnx, whisper.cpp, piper, tallow, cad-glib, screensavers |
| `src/emacsctl` | standalone kubectl-style D-Bus CLI (alias `cmacsctl`) |
| `tools/cmacs-mcp/` | `cmacs-mcp` stdio-to-socket MCP shim |
| `admin/` | `cmacs-verify-fresh.sh`, `cmacs-perf.sh`, `cmacs-submodules.sh`, `cmacs-distrobox.sh` |

## Subsystem cheat-sheet (C dir -> what)

glib (loop, D-Bus, eval dispatch) · gobject (GObject <-> Lisp) · gi (call any GI library) · crispy (C scripting) · bacon (embedded shell) · gowl (compositor; bar, floatdesk, stage, hotkey, gabbrev, broadcast modules) · podomation (event automation) · libreclaw (chat gateway) · ai (providers, chat, FIM, media jobs) · ai-brigade (agents, tool registry, memory) · mcp · dbus · emacsctl · gsurf (WebKit browser) · libregnum/lrgterm/lrgvr/lrgscript (3D engine, display backend, VR, Elisp scripting) · video/audio/whisper/piper/sherpa (media + speech) · office (docx/xlsx/pptx/odt/ods/odp) · lql (query language) · dbexplorer · calculator · lsp · clawtilla · stickers · camera/handtrack/spacemouse · cintrospect/cpatch (C self-introspection, hot-patching) · screensaver · imgedit/vidstudio · roamgraph/secondbrain/gnuseye. Pure-Elisp subsystems (no C dir): transcode, transcribe, journal, redact, context, tallow, libresearch.

## Read more

- `doc_org/cmacs/overview.org`
- `doc_org/cmacs/cmacs.org`
- `doc_org/cmacs/glib.org`
- `doc_org/cmacs/cmacs-upstream-changes.org`
- `doc_org/cmacs/build.org`
- `doc_org/cmacs/gowl.org`
- `doc_org/cmacs/cmacs-lrgterm.org`
