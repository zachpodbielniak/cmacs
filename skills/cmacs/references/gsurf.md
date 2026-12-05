# gsurf — the embedded web browser

Drive cmacs's live WebKitGTK browser buffers (and their text-only gsurf-lite twin) from Elisp, MCP, D-Bus and `emacsctl`. For gsurf itself (standalone binary, `gsurfctl`, module authoring) use the separate `gsurf` skill (`deps/gsurf/skills/gsurf`).

## What it is

- `--with-cmacs-gsurf` links `libgsurf.a` statically; a `cmacs-gsurf-mode` buffer owns a live `GsurfView` painted over the window body (pgtk). Requires `--with-cmacs-glib` + `--with-pgtk`. **Off by default.**
- `--with-cmacs-gsurf-lrg` adds a GTK-free backend for `emacs --lrg`: offscreen WebKit rendered to a libregnum texture and composited by lrgterm. Same Elisp surface; `(cmacs-gsurf-lrg-supported-p)` says whether it is built. Only 2D; under `--lrg` page input falls back to untrusted DOM events.
- surf "patches" are gsurf modules (`.so`) loaded in-process: `modal`, `search_engines`, `history`, `adblock`, `dark_mode`, `containers`, `hardening`, `form_autofill`, ...
- GIR namespace `Gsurf-0.5`: `(gi-require "Gsurf" "0.5")`.
- Browser events become podomation events: `on_gsurf_navigate`, `on_gsurf_download`, `on_gsurf_permission`, `on_gsurf_crash`.

## Focus model (read before driving input)

- A buffer starts under **Emacs** control: keys go to Emacs/evil, `h/j/k/l` scroll the page, `f` = `cmacs-gsurf-follow` (link hints).
- `RET`/`i`/click = `cmacs-gsurf-focus-page` hands the page the keyboard; Escape or `C-c C-g` (`cmacs-gsurf-release-focus`) or selecting another window gives it back.
- Injected input (`cmacs-gsurf-send-key`, `-type`, `-click`, `-click-element`, the MCP input tools) **borrows** focus for the one call and returns it — agents never leave the page holding the user's keys.
- Input needs the widget realized: a page never shown on screen signals `cmacs-gsurf-error` ("not on screen yet"). gsurf-lite views are realized and accept input.

## Elisp surface

| Area | Names |
|---|---|
| Open / navigate | `cmacs-gsurf` (cmd), `cmacs-gsurf-load-uri`, `cmacs-gsurf-back`, `cmacs-gsurf-get-uri`, `cmacs-gsurf-get-title`, `cmacs-gsurf-set-zoom`, `cmacs-gsurf-browse-url` (for `browse-url-browser-function`) |
| JS | `cmacs-gsurf-run-javascript` (fire-and-forget), `cmacs-gsurf-run-javascript-async` (BUFFER SCRIPT CALLBACK — returns value), `cmacs-gsurf-add-user-script`, page→Emacs `window.cmacs.send` → hook `cmacs-gsurf-js-message-functions` (BUFFER CHANNEL PAYLOAD; data only) |
| Page input | `cmacs-gsurf-send-key` (BUF KEY &optional MODS), `cmacs-gsurf-type`, `cmacs-gsurf-click` (CSS px), `cmacs-gsurf-click-element` (selector, async callback gets `t`/`nil`/error), `cmacs-gsurf-keyval` |
| Cookies / proxy | `cmacs-gsurf-add-cookie`, `cmacs-gsurf-set-cookie-policy` (`always`/`never`/`no-third-party`), `cmacs-gsurf-set-proxy` (nil = system) — per session, so per container |
| Containers | `cmacs-gsurf-containers`, `cmacs-gsurf-container-define`, `cmacs-gsurf-container-new-temporary`, `cmacs-gsurf-container-set-network`, `cmacs-gsurf-open-in-container`, `cmacs-gsurf-open-in-temporary-container`, `cmacs-gsurf-container-id` |
| Views / tree | `cmacs-gsurf-view-id`, `cmacs-gsurf-opener-id`, `cmacs-gsurf-buffer-for-view-id`, `cmacs-gsurf-tree` (`T`) |
| Actions | `cmacs-gsurf-actions`, `cmacs-gsurf-dispatch-action` (BUF NAME → `t`/`nil`), `cmacs-gsurf-run-action` (`C-c C-x`) |
| Input modes | `cmacs-gsurf-input-mode`, `cmacs-gsurf-set-input-mode`, `cmacs-gsurf-editing-p`, `cmacs-gsurf-typing-p`, `cmacs-gsurf-blur-editable`; hooks `cmacs-gsurf-input-mode-changed-functions`, `cmacs-gsurf-editing-changed-functions` |
| Capture | `cmacs-gsurf-snapshot` (BUF FILE &optional CB FULL-PAGE), `cmacs-gsurf-print-to-pdf` (async), `cmacs-gsurf-pipe` (`\|`), `cmacs-gsurf-play-external` (`&`, `cmacs-gsurf-external-player`) |
| AI | `cmacs-gsurf-summarize` (`C-c C-s`), `cmacs-gsurf-ask` (`C-c C-a`); cap `cmacs-gsurf-ai-max-chars` |
| Inspect | `cmacs-gsurf-inspect` (`*gsurf-dom*`), `cmacs-gsurf-console` (`*gsurf-console*`), `cmacs-gsurf-keybinds-help` (`?`) |
| Bookmarks | `cmacs-gsurf-bookmark-add` (`m`), `cmacs-gsurf-bookmarks` (`C-c C-b`), store `cmacs-gsurf-bookmarks-file` |

Page hooks (abnormal): `cmacs-gsurf-load-changed-functions`, `-uri-changed-functions`, `-title-changed-functions`, `-hovered-uri-changed-functions`, `-progress-changed-functions`, `-crashed-functions`, `-favicon-changed-functions`, `-download-changed-functions` (ID URI DEST RECEIVED TOTAL STATE), `-permission-request-functions` (BUFFER ORIGIN TYPE). Popups follow `cmacs-gsurf-popup-display-function`; new-tab requests `cmacs-gsurf-new-view-display-function`.

## Caret mode and gsurf-lite

- `cmacs-gsurf-caret-mode` (off by default; `cmacs-gsurf-caret-mode-default` turns it on in new buffers): an in-page text cursor moved by `h/j/k/l w b e 0 $ gg G`, `v` to select, `y`/`M-w` copy, `RET` activate, `/` `n` `N` search. Page is never focused. Colour `cmacs-gsurf-caret-color`; hook `cmacs-gsurf-caret-functions`.
- `cmacs-gsurf-lite` (URL): renders the post-JS DOM offscreen into a real `shr` text buffer — JS runs, cookies shared with live buffers, so logins persist. Keys: `RET` `cmacs-gsurf-lite-follow`, `o` `cmacs-gsurf-lite-open`, `r` `cmacs-gsurf-lite-reload`, `C-c C-c` `cmacs-gsurf-lite-submit`, `&` `cmacs-gsurf-lite-browse-external`. Fields are editable inline; passwords never land in the extracted HTML. Late SPA content: tune `cmacs-gsurf-lite-resettle-times`, `cmacs-gsurf-lite-action-watch-times`, `cmacs-gsurf-lite-extract-settle`.
- Prefer gsurf-lite (or `gsurf_extract_text`) when an agent only needs to **read** a page.

## Downloads and permissions

- Auto-save, no prompt, into `cmacs-gsurf-download-directory` (default `~/Downloads`), deduped names. `M-x cmacs-gsurf-downloads` = manager (`g` refresh, `c` cancel, `RET` open, `d` drop row). Downloads outlive their buffer; container views' sessions are tracked too.
- Permission requests with no saved policy are **denied** (non-blocking). Persist with `cmacs-gsurf-allow-origin` / `cmacs-gsurf-deny-origin`, which edit `cmacs-gsurf-permission-policy` (`(ORIGIN TYPE VERDICT)`). Types: `geolocation notification media clipboard device-info pointer-lock`.

## Configuration and modules

- Configured from Emacs; gsurf's own YAML is ignored unless `cmacs-gsurf-load-user-config` is `t`. Explicit files: `cmacs-gsurf-config-file` (YAML), `cmacs-gsurf-config-c-file` (crispy C). Order, last wins: `cmacs-gsurf-modules` → user YAML → config-file → C config.
- `cmacs-gsurf-modules`: alist `(NAME . PLIST)`, `:enabled` plus module options. Default enables `modal`, `search_engines`, `history`. Leave chrome modules (`chromebar`, `tabs`, `omnibar`, `find_bar`, `status_bar`) off. Apply live with `M-x cmacs-gsurf-reload-config`.
- Per-module knobs (nil = leave alone, `t` = on, `off` = off): `cmacs-gsurf-containers` (+`-containers-new-tab`, `-container-definitions`), `cmacs-gsurf-hardening` (+`-hardening-options`), `cmacs-gsurf-form-autofill` (+`-form-autofill-options`), `cmacs-gsurf-dark-mode` (+`-dark-mode-style`: `off native filter dynamic`, `-dark-mode-sites`), `cmacs-gsurf-adblock` (+`-adblock-filter-lists`, `-adblock-host-files`), `cmacs-gsurf-languages`.
- Adblock lists: `make -C deps/gsurf adblock-lists` fetches EasyList/uBlock into `~/.config/gsurf/adblock/`. Trusted lists: `(:path FILE :trusted t)`.
- Runtime: `(cmacs-gsurf-modules-list)` (JSON), `(cmacs-gsurf-module-set-enabled "adblock" t)`.
- Module search order: `$CMACS_GSURF_MODULE_DIR` (set by `just run`), `$GSURF_MODULE_PATH`, `cmacs/gsurf/modules/`, `deps/gsurf/build/release/modules/`, installed `$libdir/cmacs/gsurf/modules/`.
- `gopher://` and `gemini://` are built into the view (no module).

```elisp
;;; -*- lexical-binding: t; -*-
(setq browse-url-browser-function #'cmacs-gsurf-browse-url
      cmacs-gsurf-adblock t
      cmacs-gsurf-hardening t
      cmacs-gsurf-hardening-options '(:webrtc t)
      cmacs-gsurf-dark-mode t
      cmacs-gsurf-dark-mode-style 'dynamic
      cmacs-gsurf-containers t
      cmacs-gsurf-containers-new-tab "default")
(cmacs-gsurf-container-define "work" "Work" "#89b4fa")
(cmacs-gsurf-allow-origin "https://maps.example.com" "geolocation")
```

## Remote surfaces

MCP tools (registry tools; `buffer` defaults to the most recently opened gsurf buffer; `^gsurf_` is in cmacs-ai's default allowlist):

| Tool | Args |
|---|---|
| `gsurf_open` / `gsurf_navigate` | url / url, [buffer] |
| `gsurf_back` `gsurf_forward` `gsurf_reload` `gsurf_stop` | [buffer] |
| `gsurf_current` `gsurf_list` `gsurf_get_uri` `gsurf_get_title` `gsurf_modules_list` | read-only |
| `gsurf_lite_open` / `gsurf_extract_text` | url / [buffer] — read page text |
| `gsurf_click` `gsurf_click_element` `gsurf_type_text` `gsurf_press_key` | trusted input |
| `gsurf_set_cookie` `gsurf_set_zoom` `gsurf_permission_policy` `gsurf_toggle_module` | state |
| `gsurf_run_action` `gsurf_list_actions` `gsurf_list_containers` | actions |
| `gsurf_download_list` `gsurf_download_cancel` | downloads |
| `gsurf_snapshot` `gsurf_print_pdf` | file, async |
| `gsurf_eval_js` | script — fire-and-forget, no return value |

D-Bus interface `org.cmacs.Editor1.Gsurf`; `emacsctl gsurf` verbs: `open navigate back forward reload stop url title current list modules zoom lite text downloads download-cancel click click-element module action actions containers js snapshot pdf permission type key cookie`.

```json
{"tool": "gsurf_lite_open", "arguments": {"url": "https://www.gnu.org/software/emacs/"}}
{"tool": "gsurf_extract_text", "arguments": {"buffer": "<name returned by gsurf_lite_open>"}}
{"tool": "gsurf_click_element", "arguments": {"selector": "input[name=q]"}}
{"tool": "gsurf_type_text", "arguments": {"text": "org-mode\n"}}
```

```bash
src/emacsctl gsurf open https://lwn.net
src/emacsctl gsurf current
src/emacsctl gsurf text
src/emacsctl gsurf snapshot /tmp/lwn.png
```

## Agent rules

- Read with `gsurf_lite_open` + `gsurf_extract_text`; open a live buffer only when the user should see it.
- `gsurf_eval_js` returns nothing — to read values, extract text or use `cmacs-gsurf-run-javascript-async` in Elisp.
- Never set cookies or grant permissions the user did not ask for; never type credentials into pages.
- To summarise over MCP, compose `gsurf_extract_text` with the `ai_*` tools.
- `cmacs-gsurf-error: gsurf backend unavailable` under `--batch` is expected (no display).
- After editing `lisp/cmacs/cmacs-gsurf*.el`, clear the `.elc`/`.eln` caches.

## Read more

- doc_org/cmacs/cmacs-gsurf.org
- lisp/cmacs/cmacs-gsurf.el, lisp/cmacs/cmacs-gsurf-control.el, lisp/cmacs/cmacs-gsurf-lite.el, lisp/cmacs/cmacs-gsurf-tools.el
- cmacs/dbus/cmacs-dbus-forward-table.h (Gsurf rows), cmacs/emacsctl/ctl-cmd-alias.c
- deps/gsurf/skills/gsurf (the separate `gsurf` skill)
