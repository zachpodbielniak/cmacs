# gowl bar: plugins, panels, toasts, slots

Put things on the gowl bar from cmacs (slots, toasts, LQL watches) and write bar plugins without crashing the session.

## Pick the right mechanism

| Need | Use | Runs where |
|---|---|---|
| A one-off on-screen notice | `gowl-bar-notify` / `cmacs-gowl-bar-toast` | compositor overlay (above fullscreen) |
| A live item whose content Emacs knows | bar slot: `cmacs-gowl-bar-slot-set`, `cmacs-gowl-bar-define-slot` | Emacs pushes, the shipped `slot` plugin draws |
| A query result on the bar | `cmacs-lql-define-watch ... :bar` | LQL worker, slot filled from its callback |
| A new widget with its own panel | bar plugin (`.so` or crispy `.c`) | IN the compositor process |
| Rearrange shipped widgets | `cmacs-gowl-bar-configure-top` / `-bottom` with `widgets-<region>-add`/`-remove` | bar config |

Prefer slots over plugins: they cannot crash the compositor and survive restarts.

## Toasts

- `(gowl-bar-notify SUMMARY &optional BODY PANEL)` -- PANEL is a widget id (`"network"`, `"audio"`); clicking the toast opens that widget's dropdown. Critical toasts never expire.
- `(cmacs-gowl-bar-toast SUMMARY &optional BODY PANEL)` -- interactive wrapper; signals if no gowl/bar.
- `gowl-bar-dismiss` clears all toasts. `gowl-bar-panel WIDGET` opens a dropdown (nil closes).
- Notification text is untrusted (any bus client, web pages): the `*notifications*` buffer and log file hold it with only http(s)/mailto links live; action links are `(cmacs-notify-daemon-invoke-action ID POSITION)`. A `cmacs-notify-daemon-functions` hook gets the raw plist -- never splice it into Lisp, Org or a shell command.
- `cmacs-gowl-bar-toast-mode` mirrors `cmacs-notify` notifications onto the bar; filters `cmacs-gowl-bar-toast-urgencies` (default `(normal critical)`), routing `cmacs-gowl-bar-toast-panel-rules` (app regexp -> widget). While on, it registers `cmacs-gowl-bar--toast-shows-p` on `cmacs-notify-daemon-displayed-elsewhere-functions`, so a toasted notification no longer also pops `*notifications*` into the selected window (`cmacs-notify-daemon-pop-to-buffer-urgencies`); with gowl down the pop returns.
- IPC form: `gowl bar-notify 'Summary|Body|network'` (see skill **gowl-msg**). For another program's notifications use `gowl bar-toast '{"key":K,"summary":..,"body":..,"urgency":0-2,"timeout":ms}'` (same key replaces; filtered by `notify-discard`/`notify-dnd`), `gowl bar-toast-close K`, `gowl bar-toasts` (id, urgency, timeout, public key -- never the text). Keys under `private:` are reserved: only the bar's secret per-instance prefix (object data `gowl-bar-private-key-prefix`, never on the socket) is accepted there, which is how notifyd keys its toasts so a socket client cannot close or replace them. A bar plugin that faults is quarantined, dropped and deliberately leaked (its `destroy` never runs); with nested guarded calls the innermost plugin is blamed.

## Bar slots (`lisp/cmacs/cmacs-gowl-bar-slots.el`)

- `(cmacs-gowl-bar-slot-set ID &rest PLIST)` creates or changes a slot; only named keys change. Remembered across bar/compositor restarts.
- Keys: `:text`, `:icon`, `:role` (theme role, never hex), `:tooltip`, `:urgency` (`low`/`normal`/`critical`), `:region` (`left`/`center`/`right`), `:order` (negative = before the region's widgets), `:bar` (`top`/`bottom`), `:output` ("eDP-1"), `:on-click` (fn of plist `(:id :button :modifiers :output)`, run from a timer in Emacs), `:owner`, `:ttl` (seconds).
- `cmacs-gowl-bar-slot-remove ID`, `cmacs-gowl-bar-slot-clear &optional OWNER`, `cmacs-gowl-bar-slot-list &optional LIVE`, `cmacs-gowl-bar-slot-refresh`, `cmacs-gowl-bar-slot-id NAME` (sanitises a name).
- `(cmacs-gowl-bar-define-slot ID &rest PLIST)` (macro) adds `:update` (fn -> string, nil, or plist) and `:every` seconds. **`:update` runs on the thread the whole desktop waits on: read state Emacs already has; never spawn, hit the network, or prompt.** For slow work, set the slot from an async callback.
- Placement between specific widgets: put `slot:ID` in the bar's widget list.
- Options: `cmacs-gowl-bar-slots-owner` (default `"cmacs"`), `cmacs-gowl-bar-slots-max-text`. Valid roles: `cmacs-gowl-bar-slot-roles`.
- Primitives: `gowl-bar-slot-set` (ID FIELDS-alist), `gowl-bar-slot-remove`, `gowl-bar-slot-clear`, `gowl-bar-slot-list`. IPC: `bar-slot-set`, `bar-slot-remove`, `bar-slot-clear`, `bar-slot-list`; JSON-RPC `bar.slot.set` etc.
- Agents: LQL watches owned by an agent get no `:bar`; an agent may not write on the user's bar.

```elisp
;;; -*- lexical-binding: t; -*-
(require 'cmacs-gowl-bar-slots)

;; Org clock on the left, refreshed every 30 s, click jumps to it
(cmacs-gowl-bar-define-slot clock-in
  :region 'left :role 'accent
  :update (lambda ()
            (and (bound-and-true-p org-clock-current-task)
                 (substring-no-properties org-clock-current-task)))
  :every 30
  :on-click (lambda (_click) (org-clock-goto)))

;; Pushed from an async process sentinel, not polled
(defun my/build-status (ok)
  (cmacs-gowl-bar-slot-set "build"
    :text (if ok "build ok" "build FAILED")
    :role (if ok 'green 'red)
    :urgency (if ok 'low 'critical)
    :ttl 3600))
```

## LQL watch on the bar

- `(cmacs-lql-define-watch NAME QUERY &rest PLIST)` / `(cmacs-lql-watch NAME QUERY &rest PLIST)`; `:bar` is `t` ("NAME: N"), a format string (`"{n}"` column refs), a function of the rows, or a plist of slot keys plus `:format`, `:empty`.
- One slot per watch, created on first result, removed when the watch is paused/removed. `:toast t` raises a toast per change. Sinks: `lisp/cmacs/cmacs-lql-watch-sinks.el`.

```elisp
(cmacs-lql-define-watch inbox
  "fetch notes | filter para == \"inbox\" | summarize n = count()"
  :every 300
  :bar "inbox {n}")
```

## Configuring shipped widgets

- `cmacs-gowl-bar-configure-top ALIST` / `cmacs-gowl-bar-configure-bottom ALIST` (string pairs) wrap `gowl-bar-configure`.
- Setting `widgets-left|center|right` replaces a region; amendment keys `widgets-right-add`, `widgets-right-remove`, ... (prefix `bottom-` for the bottom bar) change one widget and keep the shipped layout. Send the `-remove` first: additions are not deduplicated.
- Inspect: `cmacs-gowl-bar-widgets`, `cmacs-gowl-bar-plugins` (commands); `gowl-bar-widgets`, `gowl-bar-plugins` (DEFUNs). Visibility: `gowl-set-bar-visible`, `gowl-bar-visible-p`.
- Palette: the bar follows the session palette (`gowl-set-palette`, `gowl-list-palettes`); `theme-<role>` overrides one role.
- Roles: base mantle crust surface surface-alt overlay text subtext muted accent red green yellow blue mauve teal peach pink sapphire sky lavender flamingo rosewater maroon.
- `cmacs-gowl-bar-rewrite-keybind` (Super+e) opens the ai-rewrite panel on the selection (`lisp/cmacs/cmacs-gowl-bar-widgets.el`).

```elisp
(cmacs-gowl-bar-configure-top
 '(("widgets-right-remove" . "tailscale")
   ("widgets-right-add" . "slot:build")))
```

## Writing a plugin

- Location: `cmacs-gowl-bar-plugin-directory` (default `~/.config/gowl/bar-plugins/`). Search path also: `plugin-dir` setting, `$GOWL_BAR_PLUGIN_DIR`, `~/.local/share/gowl/bar-plugins`, `/usr/share/gowl/bar-plugins`. Name resolves `<name>`, `<name>.so`, `<name>.c`.
- `.c` is compiled through crispy and cached by content hash; extra flags via `#define CRISPY_PARAMS "$(pkg-config --cflags --libs json-glib-1.0)"`.
- Start from `deps/gowl/data/example-bar-plugin.c` (pomodoro with panel).
- Shape: a `GowlBarPluginVTable` (first member `size` = `sizeof` as compiled) + `GowlBarPluginDesc` array returned by exported `gowl_bar_plugin_query`. **Use the vtable form**: it hot-reloads; a GType cannot be unregistered.
- Threads: `poll`, `draw`, `measure`, `click`, `scroll`, `panel`, `action` run on the compositor dispatch thread -- never spawn, block or hit the network there. `poll_async` runs on a worker and may only call `set_label`/`set_icon`/`set_color`/`set_tooltip`. Use `gowl_bar_plugin_spawn()` / `gowl_bar_plugin_queue_work()` for blocking work. Never register on GLib's default context.
- Colour: `gowl_bar_plugin_set_color(plugin, GOWL_BAR_COLOR_PEACH)` -- a role; hard-coded hex fails the source guard for shipped plugins.
- Panels are *described*, the host renders: `gowl_bar_panel_new()`, `gowl_bar_panel_add_hero`, `_add_field_pair`, `_add_slider`, `_add_buttons`; item kinds HERO, SECTION, LABEL, FIELD, FIELD_PAIR, SEPARATOR, SLIDER, TOGGLE, BUTTONS, ROW, PROGRESS, GRAPH, CALENDAR, SPACER, ENTRY, CANVAS. Panel build must be cheap; refresh with `gowl_bar_plugin_refresh_panel()`.
- Per-output differences: implement `signature`; one plugin set serves every screen (`gowl_bar_plugin_get_monitor()`).

```c
#include <gowl/barkit/gowl-bar-plugin.h>
#include <gowl/barkit/gowl-bar-plugin-proxy.h>
#include <gowl/barkit/gowl-bar-registry.h>

static void
hello_poll(GowlBarPlugin *plugin, gpointer data)
{
	(void)data;
	gowl_bar_plugin_set_label(plugin, "hello");
}
/* vtable: { sizeof(GowlBarPluginVTable), NULL..., hello_poll, ... }
 * see deps/gowl/docs/bar.org "The shape of one" for the full slot list */
```

## Loading and containment

- Elisp: `cmacs-gowl-bar-plugin-load PATH`, `cmacs-gowl-bar-plugin-reload NAME`, `cmacs-gowl-bar-plugin-unload NAME`, `cmacs-gowl-bar-plugin-clear NAME`. DEFUNs: `gowl-bar-plugin-load`, `-reload`, `-unload`, `-clear`, `gowl-bar-quarantined`.
- Every plugin entry point (poll, async poll/work, measure, draw, signature, interval, configure, activate, deactivate, click, scroll, every panel call) runs under `gowl_bar_guard_call`: SIGSEGV/BUS/FPE/ILL/ABRT unwind, quarantine the plugin, raise a critical toast. The faulted instance is never called again (not even `deactivate`/`panel_closed`) and every instance of that plugin is taken off the bar at the next tick.
- A load that kills the session anyway is caught by `$XDG_STATE_HOME/gowl/bar-plugins.journal`: next start quarantines it. Clear with `gowl bar-plugin-clear NAME` after fixing.
- A `.c` plugin is compiled on the bar's own thread: load/reload answer `building ...`, the result is a later log line, plus a toast on failure. Reload takes a rebuilt `.so`; one built on a GType factory is refused with an error and the old one keeps running until a restart.
- Unload leaves the `.so` mapped (pending callbacks may point into it).
- Heap corruption that crashes later is NOT recoverable -- test plugins in a headless child (`just test-rig`), never by loading into the user's live session.

```bash
./src/emacsctl eval '(gowl-bar-quarantined)'   # read-only check
gowl bar-plugin-reload pomodoro                 # via gowl-msg, user's own shell
```

## Read more

- `deps/gowl/docs/bar.org` (Theming, Slots, Panels, Toasts, Writing a plugin, Containment), `deps/gowl/docs/bar-widgets/`
- `doc_org/cmacs/cmacs-gowl-bar-slots.org`, `doc_org/cmacs/cmacs-lql-watch.org` (#bar), `doc_org/cmacs/gowl/bar-widgets.org`, `doc_org/cmacs/gowl/bar-widgets-extended.org`
- `deps/gowl/data/example-bar-plugin.c`
- Skill **gowl-msg** (`bar-notify`, `bar-slot-*`, `bar-plugin-*` over the IPC socket)
