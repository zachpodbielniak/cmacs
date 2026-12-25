---
name: cmacs
description: >
  Use, configure, build and drive cmacs, the GNU Emacs fork with GLib/GObject, the gowl Wayland
  compositor, AI agents, speech, a browser, LQL, office, 3D/VR and ~50 more C subsystems: what it
  adds over Emacs, IS-CMACS-* flags, init.el/init.c, MCP tools, emacsctl, D-Bus, safety rules.
  Use for "cmacs", emacsctl, cmacs-*/gowl-* functions, or a live cmacs session.
---

# Skill: cmacs

cmacs is a personal fork of GNU Emacs that embeds GLib/GObject, a wlroots Wayland compositor (gowl), an AI fabric, offline speech, a WebKit browser, a query language, office documents, a raylib game engine, VR and much more as **C primitives (DEFUNs) plus Elisp**, each behind a `--with-cmacs-<name>` configure flag. A running cmacs is reachable from outside through an **MCP server**, the **`emacsctl`** CLI and **D-Bus** — so an agent can read and drive the editor, and under `emacs --gowl` the whole desktop. This skill is the map: what exists, how to reach it, how to configure it, and the rules that keep you from breaking the session you are standing in.

## When to Use

- The user mentions cmacs, `emacsctl`/`cmacsctl`, `emacs --gowl`, `--lrg`, `--bacon`, `--crispy`, crispy `init.c`, `IS-CMACS-*`, or any `cmacs-*` / `gowl-*` function.
- You have `mcp__cmacs__*` tools, or must act on the user's editor, windows, desktop, notes, mail, speech, browser, or AI agents.
- Configuring cmacs (`init.el`, `~/.config/cmacs/init.c`), building it, or adding a feature to this source tree.
- Explaining how something in cmacs differs from stock GNU Emacs.

## Prerequisites

- A cmacs build (`src/emacs` in the tree, or installed `emacs` + `emacsctl`). Building: [references/build-install.md](references/build-install.md).
- For live work: a running instance — check with [scripts/cmacs-probe.sh](scripts/cmacs-probe.sh).
- In the source tree, `AGENTS.md` and `doc_org/cmacs/*.org` are authoritative; this skill summarises them and names the doc to read for depth.

## Safety rules (read before touching a live instance)

1. **A `--gowl` instance IS the user's desktop.** Every eval runs synchronously on the compositor's thread. Only tiny, O(1), read-only evals: never `mapatoms`, unbounded loops, anything over all buffers/symbols, or anything that can signal mid-compositor. A hang or crash kills the whole Wayland session and every app in it. Prefer a dedicated MCP tool over `eval`; prefer static source reading over live probing; when unsure, give the user a one-liner to run instead.
2. **Never prompt from an RPC eval.** D-Bus/MCP/emacsctl evals bind `inhibit-interaction`; anything that calls `read-string`/`yes-or-no-p` errors (or wedges). Do not work around it.
3. **Redaction fails closed.** `cmacs-redact-*` withholds excluded windows/buffers/URLs from models. Do not bypass it, and do not ask which rule matched — it never says.
4. **The media spend gate is in C and only a human passes it.** Higgsfield/Meshy/PixelLab jobs need `cmacs-ai-media-approve` (ComfyUI and ACE-Step are the user's own servers and run at once, through the same gate); never resubmit a job whose answer was lost (`unknown` is final).
5. **Destructive brigade tools have `:undo`.** Your actions are logged; the user can undo them (Super+Ctrl+z). You can undo only your own.
6. **Never pattern-kill** (`pkill -f`, `killall`) on this host — image builds share command-line words. Kill the PID you started.
7. **Never test on the live session.** GUI/compositor tests run in the rig (`just test-rig`) or a private headless gowl. Never `bootc usr-overlay` or install host packages without asking; report Fedora package names instead.
8. **Stale `.elc`/`.eln` lie.** After editing `lisp/cmacs/*.el`, delete the compiled copies before concluding a change "does not work" ([references/build-install.md](references/build-install.md)).

## Instructions

### 1. Find out what is available

```bash
bash scripts/cmacs-probe.sh            # pids, --gowl or not, MCP socket, compiled features
bash scripts/cmacs-probe.sh --no-eval  # touch nothing inside the editor
```

Inside the editor: `(cmacs-compiled-features)` lists feature symbols; every `IS-CMACS-<NAME>` variable is always bound (t/nil); `(cmacs-feature-p 'gowl)` tests one. The MCP tool `capability_doctor` reports tool families that failed to load. A feature absent from the build has no DEFUNs — do not call them.

### 2. Choose a surface

| Need | Use | Notes |
|---|---|---|
| A specific action with a tool for it | MCP `mcp__cmacs__<tool>` | Preferred: typed params, redaction, undo, lock-safe |
| Anything else, from a shell | `emacsctl eval '(EXPR)'`, `emacsctl tool GROUP VERB --arg v` | `--instance=PID`, `-o json`, `--host user@box` |
| Scripted client / another program | D-Bus `org.cmacs.Editor1.*` | Same dispatch as emacsctl |
| Configuration that persists | `init.el` / `~/.config/cmacs/init.c` | [templates/init.el.template](templates/init.el.template) |
| Many tools for an agent | `cmacs-brigade-deftool` | [templates/brigade-tool.el.template](templates/brigade-tool.el.template) |

Details, socket paths and the eval rules: [references/remote-control.md](references/remote-control.md). Every non-destructive brigade tool is also `emacsctl tool GROUP VERB` (`gowl_list_clients` → `emacsctl tool gowl list-clients`); a `:destructive` tool stays off D-Bus and the CLI unless its `:surfaces` names them.

### 3. Route the task

Read the reference for the area before acting; each ends with the `doc_org` files to read for depth.

## Feature routing

| Feature (`configure` name) | What it is | Read |
|---|---|---|
| core, launch modes, flags | How cmacs differs from Emacs; `--gowl` `--lrg` `--bacon` `--crispy` `--calc` `--cmacs-lsp` `--mcp-relay` | [differences-from-emacs.md](references/differences-from-emacs.md) |
| build | `just bootstrap`, flags, rebuild rules, stale caches, containers | [build-install.md](references/build-install.md) |
| config | `init.el`, crispy `init.c`, `IS-CMACS-*`, key defcustoms | [configuration.md](references/configuration.md) |
| `mcp`, `emacsctl` | MCP server, `emacsctl`/`cmacsctl`, D-Bus, eval safety | [remote-control.md](references/remote-control.md) |
| `glib`, `gi` | GLib loop, GObject bridge, call any GI library from Elisp | [glib-gobject-gi.md](references/glib-gobject-gi.md) |
| `crispy`, `bacon` | C scripting, embedded shell, `libcmacs-api.so` | [crispy-bacon-api.md](references/crispy-bacon-api.md) |
| `podomation` | Event automation engine, `.pod` rules, REPL | [podomation.md](references/podomation.md) |
| `gowl` | The compositor: clients, tags, layouts, staging, hop | [gowl-core.md](references/gowl-core.md) |
| `gowl` modules, `stickers` | floatdesk, hotkey, broadcast, gabbrev, transitions, stickers/emoji, text fields | [gowl-modules.md](references/gowl-modules.md) |
| `gowl` bar | Bar plugins, panels, toasts, Elisp bar slots | [gowl-bar.md](references/gowl-bar.md) |
| keys | cmacs-specific global key bindings | [keybindings.md](references/keybindings.md) |
| `ai` | Providers, chat, region commands, FIM, `cmacs-ai-call`, AI menu | [ai.md](references/ai.md) |
| `ai-brigade` | AI fabric: `cmacs-brigade-deftool`, agents, memory, undo, plans | [ai-brigade.md](references/ai-brigade.md) |
| media jobs | ComfyUI/ACE-Step (music)/Higgsfield/Meshy/PixelLab behind the C spend gate | [ai-media.md](references/ai-media.md) |
| `libreclaw`, `clawtilla` | Chat gateway; agent-fleet client and office view | [libreclaw-clawtilla.md](references/libreclaw-clawtilla.md) |
| `whisper`, `piper`, `sherpa`, `audio` | STT, dictation, TTS, speech engine, voice loop | [voice-speech.md](references/voice-speech.md) |
| `gsurf`, `gsurf-lrg` | Embedded WebKit browser buffers | [gsurf.md](references/gsurf.md) |
| `office`, `dbexplorer` | docx/xlsx/pptx/odt/ods/odp editing; database explorer | [office-dbexplorer.md](references/office-dbexplorer.md) |
| `lql` | Queries over files/git/logs/editor state; watches, charts, dashboards | [lql.md](references/lql.md) |
| `libresearch`, `tallow` | Metasearch client; Tallow language tooling | [libresearch-tallow.md](references/libresearch-tallow.md) |
| `journal`, redact, contexts | Activity journal, model-facing redaction, named contexts | [journal-redact-context.md](references/journal-redact-context.md) |
| `secondbrain`, `roamgraph` | PARA notes, ingest, ARMS rings, org-roam graph | [secondbrain-roamgraph.md](references/secondbrain-roamgraph.md) |
| `calculator`, `lsp`, `cad` | GNU Calc wrapper, in-binary LSP servers, CAD | [calculator-lsp-cad.md](references/calculator-lsp-cad.md) |
| `cintrospect`, `cpatch`, `print` | C self-introspection, hot-patching, print-to-cmacs | [introspection.md](references/introspection.md) |
| `org-ex` | live widgets in Org (`#+ORGEX: t`), channels, JS bridge, tablet ink (`cmacs-ink-mode`) | [org-ex.md](references/org-ex.md) |
| `libregnum`, `lrgscript`, `gnuseye`, `screensaver` | 3D scene buffers, lrgeditor (`lrgeditor_query`/`_request`), Elisp games and 3D levels, globe, animated wallpapers, path-traced stills | [libregnum-family.md](references/libregnum-family.md) |
| `lrgterm`, `lrgvr` | `emacs --lrg` display backend, 3D workspace, OpenXR headset | [lrgterm-vr.md](references/lrgterm-vr.md) |
| `imgedit`, `vidstudio`, `transcode`, `transcribe`, `video` | Image/video editors, batch transcoding and transcription, video overlay | [media.md](references/media.md) |
| `lattice` | Matrix client (`M-x cmacs-lattice`) over the lattice daemon | [matrix.md](references/matrix.md) |
| `camera`, `handtrack`, `spacemouse` | Camera capture, hand tracking, 6DOF input | [devices.md](references/devices.md) |
| tests, crashes, perf | `check-cmacs`, rig, `perf-compare`, gdb on core dumps | [testing-debugging.md](references/testing-debugging.md) |

Related skills (installed by `make install-skills`): `gowl-msg` (gowl IPC/JSON-RPC), `gowl-hop` (live window migration), `gsurf`, `lql` (the language), `tallow`, `podomation-dsl`, `skill-libregnum`, `clawtilla`; also `libresearch` and `immutablue` when installed.

### 4. Configure

Put Elisp in `init.el` and branch on the always-bound flags; put C in `~/.config/cmacs/init.c` (run through crispy after `init.el`). Adapt [templates/init.el.template](templates/init.el.template) and [templates/init.c.template](templates/init.c.template). Desktop hotkeys: [templates/gowl-hotkey.el.template](templates/gowl-hotkey.el.template). Standing queries: [templates/lql-watch.el.template](templates/lql-watch.el.template). Full list of what to set: [references/configuration.md](references/configuration.md).

### 5. Change cmacs itself (source tree)

Follow `AGENTS.md`: new features go in new files under `cmacs/<sub>/` and `lisp/cmacs/`, minimal guarded edits to upstream files, a `--with-cmacs-<name>` flag added to every default-flag location and to `cmacs/core/cmacs-features.c`, docs in both `doc_org/cmacs/*.org` and `doc/cmacs/cmacs.texi`, and **this skill updated in the same commit** (`make check-skill`; `test/cmacs/cmacs-skill-tests.el` fails when a feature has no row above). Testing: [references/testing-debugging.md](references/testing-debugging.md).

## Output Format

- Actions on a live instance: report what you called (tool + arguments, or the `emacsctl` line) and its result; say when a destructive tool's undo is available.
- Config changes: a snippet for `init.el` or `init.c`, feature-gated with `IS-CMACS-*`, using only names verified in source.
- Source changes: per `AGENTS.md` (Conventional Commits with scope, docs + skill in the same commit).

## Examples

### Example: tile the desktop and focus the browser (MCP, `--gowl` session)

**Input:** "Put my windows in monocle and bring Firefox forward."

**Result:** two destructive-but-undoable tool calls, no `eval` on the compositor:

```json
{"tool": "mcp__cmacs__gowl_set_layout",   "arguments": {"layout": "monocle"}}
{"tool": "mcp__cmacs__gowl_focus_client", "arguments": {"pattern": "firefox", "by": "app-id"}}
```

Both are destructive, so they are not on `emacsctl tool` (D-Bus/CLI need an explicit `:surfaces`). Both are logged; Super+Ctrl+z undoes them.

### Example: what is open, as a query (read-only)

**Input:** "Which unsaved file buffers do I have?"

**Result:**

```json
{"tool": "mcp__cmacs__lql_query",
 "arguments": {"query": "fetch buffers | filter modified == true | filter is_not_null(file) | fields name, file"}}
```

LQL NULL is three-valued: test presence with `is_not_null(x)`, never `x != null`.

### Example: file a URL into the second brain

**Input:** "Save this article to my notes under resources."

**Result:** an asynchronous job; poll its status rather than waiting in one call:

```json
{"tool": "mcp__cmacs__secondbrain_ingest",
 "arguments": {"input": "https://example.org/article", "para": "resources", "tags": "reading"}}
{"tool": "mcp__cmacs__secondbrain_ingest_status", "arguments": {}}
```

The note lands as Org with `:ID:`, summary, `* See also` links and an `00_index.org` bullet.

### Example: publish an editor capability to every agent

**Input:** "Let my agents count words in a buffer."

**Result:** add to init (from [templates/brigade-tool.el.template](templates/brigade-tool.el.template)):

```elisp
(cmacs-brigade-deftool my-word-count
  "Count the words in a buffer the user has open."
  ((buffer string "Buffer name, as list_buffers shows it"))
  :group 'my
  (with-current-buffer (or (get-buffer buffer) (user-error "No buffer %s" buffer))
    (format "%d words" (count-words (point-min) (point-max)))))
```

It is now `my_word_count` over MCP, `emacsctl tool my word-count --buffer notes.org`, and a tool for in-process agents.

## Constraints

- Never run heavy, unbounded or error-prone evals against a `--gowl` instance; never eval anything that prompts.
- Never bypass redaction, the media spend gate, brigade undo, or an agent scope's allowlist.
- Never invent a function, variable, tool or key: grep `lisp/cmacs/`, `cmacs/`, or ask the live instance (`fboundp`, `describe_function`).
- Never pattern-kill processes, run `bootc usr-overlay`, or install host packages without asking.
- Never test GUI or compositor behaviour on the live session — use the rig or a private headless gowl.
- Never `DEFSYM` a name another file already DEFSYMs, never use `-Wl,-z,muldefs` or `--allow-multiple-definition`, never store an unprotected `Lisp_Object` in GLib memory (see `AGENTS.md`).

## Sync point

This skill was checked against the cmacs source at the commit below. Anything committed after it may be missing here or described wrongly. To bring the skill up to date, run `admin/cmacs-skill-drift.sh` (`make skill-drift`), which lists every change since that commit outside `skills/`. Update the skill for each one, then run `admin/cmacs-skill-drift.sh --stamp` to move this commit forward.

```text
synced-to: ceb3b51b4e90666f88cc5706d31f114132a0c558
synced-on: 2026-12-12
```
