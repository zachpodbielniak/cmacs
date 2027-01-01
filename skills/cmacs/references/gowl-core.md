# gowl core: the compositor inside cmacs

Drive, query and configure gowl (the wlroots compositor linked into cmacs) without taking down the user's desktop.

## What it is

- gowl is a C library compositor; cmacs exposes it as `gowl-*` DEFUNs (`cmacs/gowl/*.c`) plus Elisp in `lisp/cmacs/cmacs-gowl*.el`.
- `emacs --gowl` starts cmacs AS the Wayland session: Emacs is the window manager. Under it **the compositor thread is the Emacs main thread** -- anything you eval blocks every window.
- `M-x cmacs-gowl-mode` toggles it inside an already-running Emacs (`--gowl` enables it automatically). `gowl-start` creates/attaches (on a running compositor it returns t and loads only the missing default modules + wallpaper, running only their startup hooks); `gowl-stop` (mode off) runs every module's shutdown hook, joins the dispatch thread, then closes the IPC socket and releases the compositor. `gowl-stop` signals when called with the gowl lock held (from an Elisp layout or a synchronous compositor callback): stop from a timer or a command. After the compositor is gone it runs `gowl-stopped-hook` (normal hook, no lock held) -- where Lisp gives up work the compositor will never answer (edit-field / AI-field sessions use it). `gowl-running-p` says whether it is up.
- A seat session starts `gowl-session.target` (`deps/gowl/data/gowl-session.target`), which pulls in `graphical-session.target` and the Secret Service GNOME would start (`oo7-daemon.service`, `oo7-portal.service`); the Secret portal routes `oo7-portal;gnome-keyring` (`deps/gowl/data/gowl-portals.conf`). A "login keyring did not get unlocked" prompt under gowl means gnome-keyring got activated instead -- check `busctl --user status org.freedesktop.secrets` and for a stale copy of either file under `~/.config` (`doc_org/cmacs/gowl.org`, *The login keyring did not get unlocked*).
- Never free config/module manager yourself: the compositor owns them (`cmacs_gowl_hand_over_config_and_modules`). `gowl-reload-config` with no PATH replaces the config with built-in defaults (it never searches; `gowl-reload-config-from-search-path` does); take `gowl-config-object` again afterwards. To re-read the user's file call the command `cmacs-gowl-reload-config`. Every reload, gowl's own `reload-config` action and `gowl-msg reload` included, puts binds and rules added from Lisp back on top of the file's and runs `gowl-config-reloaded-hook`, where `cmacs-gowl-mode` pushes its options again; a raw `gobject-set` on `gowl-config-object` belongs on that hook.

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
- The lock must come before the FIRST gowl call, including one reached through a static helper (`cmacs-gowl-lock-test-no-compositor-reach-before-the-lock`, `test/cmacs/cmacs-gowl-lock-tests.el`). Main-thread code uses `cmacs_gowl_lock`/`cmacs_gowl_unlock`, never raw `pthread_mutex_*`.
- Scoped locks bind `inhibit-debugger`: an error under the lock reaches the caller but never opens the debugger (a recursive edit under the lock froze the session), whatever `debug-on-error`/`-signal`/`-quit` say.
- No echo-area message under the lock: use `cmacs_gowl_unbind_to_and_message`.
- RPC dispatch functions in `cmacs/glib/cmacs-eval-dispatch.c` (`cmacs_dispatch_gowl_*`) lock/unlock explicitly, with no `return` between.
- gowl never registers work on GLib's default context (`g_timeout_add`, `g_idle_add`, ...): under cmacs that context runs on Emacs's thread without the lock. Defer on the `wl_event_loop`.
- The outermost `cmacs_gowl_unlock` from any thread but the dispatch thread wakes it (an eventfd), so what Emacs's thread queued goes out at once -- no hand flushing.
- Elisp layouts (`gowl-register-layout`) run under the lock with no debugger and `inhibit-interaction` bound (a prompt signals): they must not block (no prompts, `sleep-for`, waiting on processes, real I/O); `gowl-stop` inside one is refused; errors go to `*Messages*`; only the tiled clients they were handed are placed (any other window in the result is ignored).
- Code moving or clearing seat focus asks `cmacs_gowl_keyboard_is_grabbed()` first: launcher grab, X11 popup grab (`gowl_compositor_keyboard_is_grabbed()`) or session lock (`gowl_compositor_is_locked()`). While locked, `gowl-embed-focus`, `gowl-grant-focus-to-emacs` and `gowl-return-focus-to-embed` return nil and embeds get no input at all.
- "The Emacs client" (redirect target, xwidget-leave target) is Emacs's own frame by PID, as `gowl-emacs-client`; nested there is none and `gowl-grant-focus-to-emacs` returns nil.
- Guards in `test/cmacs/cmacs-gowl-tests.el` (`cmacs-gowl-test-gowl-object-defuns-take-the-lock`, ...) fail the suite otherwise.

## Concepts

| Concept | Facts | Key DEFUNs |
|---|---|---|
| Tags | dwm tags; TAGS args are **bitmasks** (tag N = `(ash 1 (1- N))`, all 9 = 511; only tags up to the config's `tag-count` exist -- other bits are dropped, a mask with none is a no-op) except `gowl-toggle-tag-view` / `gowl-toggle-client-tag`, which take a 0-based index | `gowl-view-tags`, `gowl-set-tags`, `gowl-tag-info`, `gowl-toggle-tag-view`, `gowl-toggle-client-tag` |
| Clients | opaque client objects | `gowl-list-clients`, `gowl-focused-client`, `gowl-find-client`, `gowl-client-info`, `gowl-client-destroyed-p`, `gowl-focus-client`, `gowl-close-client`, `gowl-client-set-geometry`, `gowl-zoom-client`, `gowl-move-client-to-monitor` |
| Monitors | outputs; a nil MONITOR means the focused client's, else the selected one, never a dark output when a lit one exists. `gowl-set-monitor-enabled` moves the windows and selection off an output it switches off (D-Bus `SetMonitorEnabled` too); `gowl-set-monitor-mode` on an output that is off keeps the mode for when it comes back, without switching it on; scale is 0.25-8, else refused; `gowl-move-client-to-monitor` gives the window the target's shown tags, re-tiles both outputs, and signals for an unmapped, embedded or staged window or an output that is off/out of the layout | `gowl-list-monitors`, `gowl-focused-monitor`, `gowl-monitor-info`, `gowl-set-monitor-enabled`, `gowl-set-monitor-mode`, `gowl-set-monitor-scale`, `gowl-set-monitor-transform` |
| Layouts | `tile`, `monocle`, `tabbed`, `float`, `scrolling`, plus module layouts | `gowl-set-layout`, `gowl-get-layout`, `gowl-cycle-layout`, `gowl-list-layouts`, `gowl-set-mfact`, `gowl-set-nmaster` (both re-tile; over RPC they act on the focused monitor) |
| Focus | | `gowl-focus-direction` (`left`/`right`/`up`/`down`), `gowl-focus-last`, `gowl-focus-urgent` |
| Spawn | returns the PID; the child gets a gowl-minted xdg-activation token, so an already-running single-instance app is brought up, not just marked urgent | `gowl-spawn`, `cmacs-gowl-spawn-in-tag` |
| Rules | APP-ID/TITLE globs, TAGS bitmask, FLOATING, MONITOR (-1 any) | `gowl-add-rule`, `gowl-add-rule-full`, `gowl-list-rules`, `gowl-clear-rules`; defcustom `cmacs-gowl-float-rules` (defaults include the screenshot annotators, `swappy` and `com.gabm.satty`) |
| Keybinds | `"Super+Return"` notation; first match wins, so remove before add | `gowl-add-keybind`, `gowl-remove-keybind`, `gowl-list-keybinds`, `gowl-run-keybind` |
| Config | YAML under `~/.config/gowl/` (gated by `cmacs-gowl-config-evaluation`) | `cmacs-gowl-reload-config`, `gowl-reload-config`, `gowl-reload-config-from-search-path`, `gowl-config-reloaded-hook`, `gowl-config-get`, `gowl-config-problems` |
| Compositor commands | the IPC text-command line; while locked the socket refuses focus/view/dispatch/action/tray/`key.dispatch`/`action.run` and module commands (read-only queries excepted); batches capped at 256, event filters at 64 per connection, connections at 128, geometry clamped; no `unlock` | `gowl-run-command` |
| Events | Elisp signal hooks | `cmacs-gowl-on-focus-changed`, `cmacs-gowl-on-client-added`, `cmacs-gowl-on-tag-changed`, `cmacs-gowl-signal-disconnect`; hooks `cmacs-gowl-*-functions` (each function runs isolated: one that signals is logged and the rest still run; monitor bridges are dropped on unplug; a `cmacs-gowl-monitor-removed-functions` function gets a GONE monitor -- `gowl-monitor-info` answers `(gone . t)` and its `name`, acting on it signals `gowl-error`; hotkey/broadcast/gabbrev/floatdesk/stickers/emoji/bar-slot listeners handle module events from a timer, never inside the signal) |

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

Redaction: windows excluded by `cmacs-redact` rules are absent from lists and answer like nonexistent windows. So is a staged window the caller does not own (owner from `cmacs-gowl-stage-caller`); `gowl_focus_client` / `gowl_set_client_geometry` refuse every staged window (drive it with `stage_*`). Privileged (named in an allowlist, never swept in by `*`): the clipboard tools, `gowl_*_recording`, `gowl_macro_record`/`_run`/`_voice_match`, `gowl_hotkey_history`, `gowl_hotkey_add`, `gowl_hotkey_send`. Destructive tools declare `:undo` (see `action_log` / `action_undo`).

## Read-only DEFUNs (safe single evals)

`gowl-running-p`, `gowl-focused-client`, `gowl-focused-monitor`, `gowl-client-info`, `gowl-tag-info`, `gowl-get-layout`, `gowl-list-monitors`, `gowl-list-keybinds` (alists: key, action, arg, desc), `gowl-list-rules`, `gowl-client-count`, `gowl-monitor-count`, `gowl-tag-transition`, `gowl-socket-name`, `gowl-locked-p`, `gowl-recording-status`.

## Clipboard

- `gowl-clipboard-get` (NOT O(1): it waits for the owning client to answer, so avoid it in a live-session eval) / `gowl-clipboard-set`; `gowl-primary-selection-get` / `-set`; `gowl-clipboard-set-transient` (marked so history skips it). A selection this Emacs owns is read through `pgtk-get-selection-internal` with no Wayland round trip (only when Emacs's GDK display is gowl's own socket; a nested session still goes over Wayland). "Owns" is gowl's owner kind (`gowl_seat_get_clipboard_owner`): none -> nil, a client with Emacs's pid -> pgtk, anything else (another client, a clipboard manager, gowl's own source) -> over Wayland. nil means "no text".
- `gowl-clipboard-get` / `gowl-primary-selection-get` give up (nil) on a source that offers more than 16 MiB or is still writing 5 s after the read began; gowl's own clipboard writer closes a paste whose reader stopped reading after 30 s. `gowl-primary-selection-set` is announced like `gowl-clipboard-set` (so `gowl-clipboard-watch` hears it).
- `gowl-clipboard-transient-p` (no args): t when the current clipboard offers `x-kde-passwordManagerHint` (a password-manager copy or a gabbrev paste); nil with no clipboard or no gowl. Reads no data, so it is cheap.
- RPC lock (D-Bus `Compositor.Lock`, `emacsctl compositor lock`, bacon `GowlLock`, podomation `lock`) goes through `cmacs_gowl_lock_session()`, the same path as `gowl-lock`: the lock program, else screenlock with a PAM service; it errors rather than seal the screen with no prompt. The screenlock module is loaded with every compositor as the fallback for the compositor's own lock routes (the lock key, `gowl-msg lock`, a suspend); it auto-locks only once given an `auto-lock-timeout`. One holder at a time (screenlock module or lock program): a second lock is refused, a dead lock program's lock stays sealed and only another lock program can take it over. The idle auto-lock runs the lock command too.
- `gowl-unlock` is the user's escape hatch only: refused in any RPC/agent context, and from timers, GLib callbacks, Lisp threads, process filters (`emacsclient --eval`) and hooks -- only a command the user runs passes; from a tty use `loginctl unlock-session`; D-Bus `Compositor.Unlock`, `emacsctl compositor unlock`, `cmacsctl gowl unlock`, bacon `GowlUnlock`, podomation `unlock` all return an error. gowl's socket has no `unlock`.
- `gowl-clipboard-watch &optional PRIMARY` pushes Wayland copies into the kill ring (never a transient copy); the primary selection only with PRIMARY (`cmacs-gowl-clipboard-sync-primary` for the mode; default off, and Emacs's own selections are skipped even then). The watch is remembered: asked for before gowl runs it starts with `gowl-start`, and it comes back after `gowl-stop`/`gowl-start`; `gowl-clipboard-unwatch` forgets it. `cmacs-gowl-clipboard-sync-mode` turns watch + `interprogram-cut/paste-function` on (and restores the previous functions when turned off). The paste side returns nil while `gowl-clipboard-transient-p` (a password-manager copy), so it never reaches the kill ring.
- Secrets killed in Emacs go to the clipboard transient (out of gowl's history on disk) when `cmacs-gowl-clipboard-transient` is bound non-nil, the text has a non-nil `cmacs-gowl-transient` property, or the command is in `cmacs-gowl-clipboard-transient-commands` (default `password-store-copy`, `password-store-copy-field`). Mark a secret this way rather than calling `gowl-clipboard-set`.
- Whole-clipboard save/restore (anything that borrows the clipboard to paste): `gowl-clipboard-snapshot` -> nil (no clipboard) or `(gowl-clipboard-snapshot TRANSIENT ((MIME . BYTES) ...))`, every type as bytes, in the owner's order, under ONE 5 s deadline for the whole snapshot (the first unanswered read ends it with the forms read so far; it blocks Emacs's thread); `gowl-clipboard-restore SNAP &optional TRANSIENT` (nil clears; a snapshot with no forms is not put back; transient stays transient). Never save with `gowl-clipboard-get` -- it is nil for an image/file clipboard. Also `gowl-clipboard-mime-types`, `gowl-clipboard-get-data MIME` (unibyte; nil for Emacs's own clipboard). gabbrev's preserve-clipboard does the same in C (`gowl_seat_snapshot_clipboard_start`).
- `clipboard-changed` / `primary-selection-changed` also fire when the selection is cleared because its owner exited.
- `cmacs-gowl-kill-ring-sync` puts the kill-ring top on the clipboard and sends IPC subscribers only `EVENT clipboard emacs LENGTH` -- never the text.
- History: Super+Alt+v (menu), MCP `gowl_clipboard_list`.

## Synthetic input to the focused window

- `gowl-send-key KEYCODE PRESSED` takes the XKB keycode (evdev + 8; Escape is 9, below 8 ignored). `gowl-send-text TEXT` types each character with the modifiers and layout that produce it, Caps Lock off. `gowl-send-mouse-move X Y` moves the pointer in output-layout pixels as real motion (focus and constraints apply; refused only while locked). `gowl-send-mouse-button` (evdev code, 272 = left) and `gowl-send-scroll DX DY` (wheel notches) go through the compositor's own button/axis path. Key, text, button and scroll signal an error while the session is locked or a launcher/popup holds the keyboard; a key or button release always goes through. `gowl-cursor` signals `motion`/`button`/`axis` are live for the person's pointer only -- not while locked, not for injected input (`gowl-send-*`, agent desktop tools); `gowl-cursor-mode` is 0 normal, 1 pressed, 2 move, 3 resize; `gowl-set-cursor-mode` accepts only 0 (ends a move/resize at the next pointer event; the mode reads 0 at once). Injected input (`gowl-send-*`, `desktop_*`, broadcast, macros, hotkey Send) does not count as presence: it never resets idle, DPMS or the screenlock auto-lock; only RemoteDesktop/KVM ingress does. To type into a window without focusing it use `gowl-client-type-text` / `gowl-client-send-key` (a chord string such as "Ctrl+c").
- Virtual keyboards (wtype, on-screen keyboards) are read in their own keymap with their own modifiers; a KVM sender (input-capture inject object, portal EIS client) that disconnects has its held keys and buttons released for it.

## Screenshots and recording

- `gowl-screenshot` (MODE `desktop`/`window`/`all`, PATH; default `cmacs-gowl-screenshot-directory`), `gowl-screenshot-client` -> `(WIDTH HEIGHT DATA)` (it and `gowl-screenshot 'window`, so MCP `gowl_screenshot` with `client`, signal while the session is locked; MCP `gowl_screenshot` with `client` treats a staged window the caller does not own as no match -- the caller is the scoped socket's task, bound as `cmacs-brigade-current-call` like a brigade tool, else "mcp"), `gowl-screenshot-region`, `gowl-screenshot-monitor`, `gowl-screenshot-save-png` (signals `args-out-of-range` unless DATA holds WIDTH*HEIGHT*4 bytes). Captures are packed ARGB8888 and upright on rotated outputs.
- Commands: `cmacs-gowl-screenshot-desktop`, `-window`, `-all`.
- Window screen shares (ScreenCast portal, ext-image-copy-capture of a toplevel) are ENDED by the session lock (gowl >= 0.8.3; clients see `stopped`, the log says `lock: stopped N window capture(s)`) and refused while locked; they do not resume at unlock. Output captures are not ended -- they show the lock.
- A client wrapper outlives its window: every DEFUN that acts on a client signals `gowl-error` "window is gone" for a destroyed one. `gowl-client-info` (key `destroyed`), `gowl-client-pid` and `gowl-client-destroyed-p` still answer -- check `gowl-client-destroyed-p` before acting on a wrapper kept across events.
- Screen video: `gowl-record-start` (MODE `desktop` = the output focused at start, `window` = the focused window, refused while locked, `all`) / `gowl-record-stop`, `cmacs-gowl-record-toggle`, dir `cmacs-gowl-recording-directory`; `gowl-record-stop` returns the path at once while ffmpeg drains (up to ~13 s); the file is complete when `gowl-recording-finished-functions` runs with `(:path :success :status :frames-dropped)` (also for a recording that ended by itself); `cmacs-gowl-record-stop-and-wait` (TIMEOUT, default 20) waits for it; each hook function runs isolated, so a failing one cannot starve that wait. (`gowl-start-recording` is INPUT recording, a different thing.)

## Staged windows (`deps/gowl/docs/stage.org`)

- A staged window runs in the user's session but on a private headless output: not in the layout, not a monitor, never focused, on no tag.
- Loop: `stage_spawn` -> `stage_screenshot` -> `stage_click`/`stage_type`/... -> `stage_ready` with a note. **No tool presents a window**; the user does (bar toast, `M-x cmacs-gowl-staged`, `cmacs-gowl-stage-present`).
- Ownership: an agent sees only windows it owns (owner from the brigade caller -- `cmacs-brigade-current-call` via `cmacs-gowl-stage-caller` -- never arguments). The general `gowl_*` window tools apply the same rule.
- A window that was to map staged when every stage is taken (16 by default) or whose stage output failed maps MINIMIZED, never shown or focused; `cmacs-gowl-stage-changed-functions` gets "refused" and a toast says so. A staged window's popups stay on its stage, its idle inhibitor does not count, and an X11 one cannot move itself onto the screen.
- An agent's `stage_spawn` stages EVERY window the program maps (`cmacs-gowl-stage-spawn ... :every t` -> `gowl-stage-pid PID W H t`) until one is presented or the process exits (gowl watches it with a pidfd; the last window unmapping does NOT end it).
- Only the spawned process and its children are staged. A single-instance program (browser with its default profile, `xdg-open`, `gio open`, `emacsclient`) hands off to the user's running copy, whose window opens on THEIR screen: start a separate instance (`librewolf --new-instance --profile DIR`, Chromium `--user-data-dir=DIR`). `stage_windows` answers `Error: ...` naming a spawn that exited without a staged window.
- `stage_windows` asks `cmacs-redact-window` with the pid and leaves excluded windows out.
- Embedding (`gowl-set-client-embedded`, `gowl-embed-client`, ...) takes a window off the taskbars, the screencast window list and the IPC client list, unembedding puts it back, and an embedded window refuses fullscreen.
- `M-x cmacs-gowl-app-mode` (off by default): each new tiled window gets a buffer (`*gowl: TITLE*`) and is drawn over the Emacs window showing it; floating, embedded, staged windows and Emacs frames are skipped.
- `M-x cmacs-gowl-dashboard`: sliders for mfact/nmaster/border-width/repeat-rate/repeat-delay (`cmacs-gowl-dashboard-connect` for `:gowl-property` slider blocks in any Org buffer). Its save writes `config.generated.yaml`, never `config.yaml`: `gowl-config-generate-yaml` omits `monitors:`, `profiles:`, `modules:`, effect settings and comments -- do not write its output over a user's config.
- Compare client wrappers by `(alist-get 'id (gowl-client-info C))`, never `eq` (each DEFUN returns a new wrapper) or pid (one browser process, many windows).
- `gowl-embed`'s no-pid-match fallback never takes a staged window; a pending embed expires after `gowl-embed-pending-timeout` (10 s).
- `gowl-embed-expect-client &optional TIMEOUT PID` (default 10 s): used up by the next embed, whether the prefloat PID or the expectation caught it -- but with PID a window prefloat-embedded for ANOTHER program leaves it armed -- and expires unmet; `gowl-embed-pending-count` shows what is armed.
- Lisp: `gowl-stage-spawn`, `gowl-stage-pointer`, `gowl-stage-ready`, `gowl-present-client`, `gowl-staged-clients`, `cmacs-gowl-stage-spawn`, `cmacs-gowl-stage-peek`; hook `cmacs-gowl-stage-changed-functions`.

## gowl-hop / desktop_present

- Programs on an agent's private desktop run under gowl-hop; `desktop_present` (`program`, `note`) moves one live into the user's session as staged, already-ready windows (`cmacs-gowl-stage-expect`). X11 programs move via `xwayland-satellite`. A program is `moving` for the whole call (a concurrent present is refused); a failed move forgets the stage entry only when `hop.status` says it is attached and not in the session -- a move that may still land keeps it.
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
{"tool": "stage_spawn", "arguments": {"command": "librewolf --new-instance --profile /tmp/agent-browser https://example.org", "width": 1280, "height": 800}}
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
- Sandboxed Wayland clients (security-context, e.g. Flatpak) do not see privileged globals: input capture, virtual keyboard/pointer, data-control, screencopy/image-copy-capture, output management/power, gamma, session lock, layer-shell, foreign-toplevel management, workspace, drm-lease. A Flatpak that needs one goes through a portal, or is handed that one global by app_id (`security-context: allow:` in the gowl config).
- The IPC socket (`gowl.sock`) is never taken over: a second gowl in the same runtime dir refuses to start its IPC while another server answers, and a server unlinks the path on stop only if it is still its own file. IPC fds are CLOEXEC.
- Focus stealing: an xdg-activation request whose token names no seat (no input event behind it) only marks the window urgent, whatever `focus-on-activate` says. A layer-shell surface with `on_demand` keyboard interactivity (layer shell v4) gets the keyboard on map (TOP/OVERLAY) and on click but holds no grab -- clicking or binding to a window takes it back; only `exclusive` holds the keyboard until it unmaps (`gowl_compositor_keyboard_is_grabbed`).
- On a seat session Ctrl+Alt+F1..F12 (`XF86Switch_VT_n`) switches VT, also while locked; injected/KVM keys never do.
- Session save (`gowl-session-save`) skips staged and embedded windows (as it does overlays) and escapes titles so the file always reloads.
