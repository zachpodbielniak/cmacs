# gowl core: the compositor inside cmacs

Drive, query and configure gowl (the wlroots compositor linked into cmacs) without taking down the user's desktop.

## What it is

- gowl is a C library compositor; cmacs exposes it as `gowl-*` DEFUNs (`cmacs/gowl/*.c`) plus Elisp in `lisp/cmacs/cmacs-gowl*.el`.
- `emacs --gowl` starts cmacs AS the Wayland session: Emacs is the window manager. Under it **the compositor thread is the Emacs main thread** -- anything you eval blocks every window.
- `M-x cmacs-gowl-mode` toggles it inside an already-running Emacs (`--gowl` enables it automatically). `gowl-start` creates/attaches; `gowl-stop` (mode off) runs every module's shutdown hook, then releases the compositor. `gowl-running-p` says whether it is up.
- A seat session starts `gowl-session.target` (`deps/gowl/data/gowl-session.target`), which pulls in `graphical-session.target` and the Secret Service GNOME would start (`oo7-daemon.service`, `oo7-portal.service`); the Secret portal routes `oo7-portal;gnome-keyring` (`deps/gowl/data/gowl-portals.conf`). A "login keyring did not get unlocked" prompt under gowl means gnome-keyring got activated instead -- check `busctl --user status org.freedesktop.secrets` and for a stale copy of either file under `~/.config` (`doc_org/cmacs/gowl.org`, *The login keyring did not get unlocked*).
- Never free config/module manager yourself: the compositor owns them (`cmacs_gowl_hand_over_config_and_modules`). `gowl-reload-config` with no PATH replaces the config with built-in defaults (it never searches; `gowl-reload-config-from-search-path` does); take `gowl-config-object` again afterwards.

## Safety rules for agents (READ FIRST)

1. A `--gowl` instance IS the user's desktop. `emacsctl eval` / MCP `eval` run synchronously on the compositor thread.
2. Only tiny, O(1), read-only evals: `(gowl-running-p)`, `(gowl-focused-client)`, `(gowl-tag-info)`. Never `mapatoms`, unbounded loops, anything touching all buffers, or `(gowl-list-modules)` (documented as able to hang).
3. Never eval something that can signal mid-compositor. Prefer the typed MCP tools below -- they apply redaction and undo decisions.
4. Prefer static source reading. If you need runtime state you cannot get from a read-only tool, hand the user a one-liner.
5. Never `pkill`/`killall`; kill only a PID you started.
6. Test against a private headless child (`just test-rig`, `test/cmacs/cmacs-gowl-tests.el`), never the live session.

## The gowl lock (for anyone writing C)

- The dispatch thread holds the recursive `cmacs_gowl_mutex` across every `wl_event_loop_dispatch`.
- Every DEFUN that calls any `gowl_` function takes `cmacs_gowl_lock_scoped()` first and returns through `unbind_to (count, ...)`; it records the unlock on the specpdl so an `error` longjmp cannot leave the mutex held (a held mutex = frozen desktop).
- RPC dispatch functions in `cmacs/glib/cmacs-eval-dispatch.c` (`cmacs_dispatch_gowl_*`) lock/unlock explicitly, with no `return` between.
- gowl never registers work on GLib's default context (`g_timeout_add`, `g_idle_add`, ...): under cmacs that context runs on Emacs's thread without the lock. Defer on the `wl_event_loop`.
- Calls from Emacs's thread that queue Wayland events must flush (`wl_display_flush_clients`).
- Code moving seat focus asks `gowl_compositor_keyboard_is_grabbed()` first.
- Guards in `test/cmacs/cmacs-gowl-tests.el` (`cmacs-gowl-test-gowl-object-defuns-take-the-lock`, ...) fail the suite otherwise.

## Concepts

| Concept | Facts | Key DEFUNs |
|---|---|---|
| Tags | dwm tags; TAGS args are **bitmasks** (tag N = `(ash 1 (1- N))`, all 9 = 511) except `gowl-toggle-tag-view` / `gowl-toggle-client-tag`, which take a 0-based index | `gowl-view-tags`, `gowl-set-tags`, `gowl-tag-info`, `gowl-toggle-tag-view`, `gowl-toggle-client-tag` |
| Clients | opaque client objects | `gowl-list-clients`, `gowl-focused-client`, `gowl-find-client`, `gowl-client-info`, `gowl-focus-client`, `gowl-close-client`, `gowl-client-set-geometry`, `gowl-zoom-client`, `gowl-move-client-to-monitor` |
| Monitors | outputs | `gowl-list-monitors`, `gowl-focused-monitor`, `gowl-monitor-info`, `gowl-set-monitor-scale`, `gowl-set-monitor-transform` |
| Layouts | `tile`, `monocle`, `tabbed`, `float`, `scrolling`, plus module layouts | `gowl-set-layout`, `gowl-get-layout`, `gowl-cycle-layout`, `gowl-list-layouts`, `gowl-set-mfact`, `gowl-set-nmaster` |
| Focus | | `gowl-focus-direction` (`left`/`right`/`up`/`down`), `gowl-focus-last`, `gowl-focus-urgent` |
| Spawn | returns the PID | `gowl-spawn`, `cmacs-gowl-spawn-in-tag` |
| Rules | APP-ID/TITLE globs, TAGS bitmask, FLOATING, MONITOR (-1 any) | `gowl-add-rule`, `gowl-add-rule-full`, `gowl-list-rules`, `gowl-clear-rules`; defcustom `cmacs-gowl-float-rules` |
| Keybinds | `"Super+Return"` notation; first match wins, so remove before add | `gowl-add-keybind`, `gowl-remove-keybind`, `gowl-list-keybinds`, `gowl-run-keybind` |
| Config | YAML under `~/.config/gowl/` (gated by `cmacs-gowl-config-evaluation`) | `gowl-reload-config`, `gowl-reload-config-from-search-path`, `gowl-config-get`, `gowl-config-problems` |
| Compositor commands | the IPC text-command line | `gowl-run-command` |
| Events | Elisp signal hooks | `cmacs-gowl-on-focus-changed`, `cmacs-gowl-on-client-added`, `cmacs-gowl-on-tag-changed`, `cmacs-gowl-signal-disconnect` |

Useful defcustoms: `cmacs-gowl-autostart`, `cmacs-gowl-terminal-command`, `cmacs-gowl-default-keybindings`, `cmacs-gowl-default-layout`, `cmacs-gowl-border-width`, `cmacs-gowl-tag-transition`, `cmacs-gowl-backdrop`.

## MCP tools (verified: `lisp/cmacs/cmacs-gowl-tools.el`, `cmacs/mcp/cmacs-mcp-tools-gowl.c`)

| Group | Tools |
|---|---|
| Read-only | `gowl_list_clients`, `gowl_focused_client`, `gowl_find_client` (`pattern`, `by`: `app-id`/`title`), `gowl_list_monitors`, `gowl_list_keybinds`, `gowl_workspace_list`, `gowl_screenshot` (`mode`, `client`, `by`; PNG), `gowl_screen_text` (OCR, async), `gowl_pick_color` |
| Acting | `gowl_spawn` (`command`), `gowl_focus_client`, `gowl_close_client`, `gowl_set_client_geometry` (`pattern`,`x`,`y`,`width`,`height`), `gowl_set_layout` (`tile`/`monocle`/`float`), `gowl_workspace_switch` (`id`), `gowl_set_monitor_transform`, `gowl_reload_config` (only when `gowl-reload-config-from-search-path` exists) |
| Clipboard | `gowl_clipboard_list`, `gowl_clipboard_entry`, `gowl_clipboard_copy` |
| Input recording | `gowl_start_recording`, `gowl_drain_recording`, `gowl_stop_recording`, `gowl_recording_status` (needs gowl `input-recording` config; Super+Shift+Escape stops it) |
| Modules | `gowl_macro_*`, `gowl_broadcast_*`, `gowl_hotkey_*` -- see `gowl-modules.md` |
| Staged windows | `stage_spawn`, `stage_windows`, `stage_screenshot`, `stage_click`, `stage_drag`, `stage_scroll`, `stage_hover`, `stage_key`, `stage_type`, `stage_resize`, `stage_ready`, `stage_close` |
| Agent desktop | `desktop_launch`, `desktop_windows`, `desktop_screenshot`, `desktop_click`, `desktop_scroll`, `desktop_key`, `desktop_type`, `desktop_text`, `desktop_present` |

Redaction: windows excluded by `cmacs-redact` rules are absent from lists and answer like nonexistent windows. Destructive tools declare `:undo` (see `action_log` / `action_undo`).

## Read-only DEFUNs (safe single evals)

`gowl-running-p`, `gowl-focused-client`, `gowl-focused-monitor`, `gowl-client-info`, `gowl-tag-info`, `gowl-get-layout`, `gowl-list-monitors`, `gowl-list-keybinds` (alists: key, action, arg, desc), `gowl-list-rules`, `gowl-client-count`, `gowl-monitor-count`, `gowl-tag-transition`, `gowl-socket-name`, `gowl-locked-p`, `gowl-recording-status`.

## Clipboard

- `gowl-clipboard-get` (NOT O(1): it waits for the owning client to answer, so avoid it in a live-session eval) / `gowl-clipboard-set`; `gowl-primary-selection-get` / `-set`; `gowl-clipboard-set-transient` (marked so history skips it).
- `gowl-clipboard-watch` pushes Wayland copies into the kill ring; `cmacs-gowl-kill-ring-sync` sets that up.
- History: Super+Alt+v (menu), MCP `gowl_clipboard_list`.

## Screenshots and recording

- `gowl-screenshot` (MODE `desktop`/`window`/`all`, PATH; default `cmacs-gowl-screenshot-directory`), `gowl-screenshot-client` -> `(WIDTH HEIGHT DATA)`, `gowl-screenshot-region`, `gowl-screenshot-monitor`, `gowl-screenshot-save-png`.
- Commands: `cmacs-gowl-screenshot-desktop`, `-window`, `-all`.
- Screen video: `gowl-record-start` / `gowl-record-stop`, `cmacs-gowl-record-toggle`, dir `cmacs-gowl-recording-directory`. (`gowl-start-recording` is INPUT recording, a different thing.)

## Staged windows (`deps/gowl/docs/stage.org`)

- A staged window runs in the user's session but on a private headless output: not in the layout, not a monitor, never focused, on no tag.
- Loop: `stage_spawn` -> `stage_screenshot` -> `stage_click`/`stage_type`/... -> `stage_ready` with a note. **No tool presents a window**; the user does (bar toast, `M-x cmacs-gowl-staged`, `cmacs-gowl-stage-present`).
- Ownership: an agent sees only windows it owns (owner from the brigade caller, never arguments).
- Lisp: `gowl-stage-spawn`, `gowl-stage-pointer`, `gowl-stage-ready`, `gowl-present-client`, `gowl-staged-clients`, `cmacs-gowl-stage-spawn`, `cmacs-gowl-stage-peek`; hook `cmacs-gowl-stage-changed-functions`.

## gowl-hop / desktop_present

- Programs on an agent's private desktop run under gowl-hop; `desktop_present` (`program`, `note`) moves one live into the user's session as staged, already-ready windows (`cmacs-gowl-stage-expect`). X11 programs move via `xwayland-satellite`.
- Details: `deps/gowl/docs/hop.org` and the **gowl-hop** skill.

## Examples

```bash
# read-only, safe on a live session
./src/emacsctl compositor focused
./src/emacsctl monitor list
./src/emacsctl tool gowl find-client --pattern 'librewolf*'
./src/emacsctl eval '(gowl-tag-info)'
```

```json
{"tool": "gowl_find_client", "arguments": {"pattern": "librewolf*", "by": "app-id"}}
{"tool": "stage_spawn", "arguments": {"command": "librewolf https://example.org", "width": 1280, "height": 800}}
{"tool": "stage_ready", "arguments": {"id": 3, "note": "The form is filled in; check the totals before submitting."}}
```

```elisp
;;; -*- lexical-binding: t; -*-
;; init: rules and autostart, applied when cmacs-gowl-mode starts
(setopt cmacs-gowl-autostart '("gst"))
(with-eval-after-load 'cmacs-gowl
  (add-hook 'cmacs-gowl-mode-hook
            (lambda ()
              ;; mpv floats on tag 9 (bitmask 256), any monitor
              (gowl-add-rule "mpv" nil (ash 1 8) t -1))))

;; focus a browser or start it (lexical closure over nothing)
(defun my/browser ()
  (let ((c (gowl-find-client "librewolf")))
    (if c (gowl-focus-client c) (gowl-spawn "librewolf"))))
```

## Read more

- `doc_org/cmacs/gowl.org` (Starting, Tags and Workspaces, Staged windows), `doc_org/cmacs/gowl/screenshot-recording.org`, `doc_org/cmacs/gowl/clipboard-sync.org`, `doc_org/cmacs/gowl/multi-display.org`
- `deps/gowl/docs/stage.org`, `deps/gowl/docs/hop.org`, `deps/gowl/docs/ipc.org`, `deps/gowl/docs/architecture.org`, `deps/gowl/docs/mcp.org`
- `AGENTS.md` (gowl row, gowl lock, gowl-stop paragraphs)
- Skills: **gowl-msg** (IPC socket / JSON-RPC from a program), **gowl-hop** (live migration)
