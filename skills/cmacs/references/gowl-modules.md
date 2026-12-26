# gowl modules from cmacs

What each gowl module does under `cmacs --gowl`, how to turn it on and configure it from Elisp, and which MCP tools reach it.

## Loading model

- Modules are `.so` files in `deps/gowl/modules/*` (tree builds: `deps/gowl/build/release/modules`, exported as `CMACS_GOWL_MODULE_DIR` by `just run` / `just gowl`).
- DEFUNs: `gowl-enable-module` (NAME: find, load, activate, startup), `gowl-disable-module` (NAME, returns t if found), `gowl-load-module` (path or bare name), `gowl-load-modules-from-dir`, `gowl-configure-module` (NAME ALIST of string pairs).
- Do NOT eval `(gowl-list-modules)` on a live session (AGENTS.md lists it as able to hang the compositor). Ask a module about itself instead: `(gowl-run-command "floatdesk-status")`.
- `cmacs-gowl-mode` start sequence (`lisp/cmacs/cmacs-gowl.el`) requires each `cmacs-gowl-<x>.el` and calls its `--on-start` (edit-field, ai-field, context, undo: `-setup`; stage: require only): input-remap, macro, broadcast (only if `cmacs-gowl-broadcast-enable` or defined), hotkey (only if `cmacs-gowl-hotkey-enable` or configured), floatdesk, edit-field, ai-field, context, brigade undo, gabbrev, stickers, emoji, bar slots, stage, power.
- Pattern every module file follows: definitions made before the compositor starts are remembered and installed at start, and reinstalled after a restart. So configure in `init.el` with `with-eval-after-load`.

| Module | Default under cmacs | Elisp file | Turn on / off |
|---|---|---|---|
| floatdesk | loaded, floats nothing | `cmacs-gowl-floatdesk.el` | `cmacs-gowl-floatdesk-start`; per tag Super+w |
| gabbrev | loaded, expanding (`;reword`/`;fix` refuse a window `cmacs-redact` excludes) | `cmacs-gowl-gabbrev.el` | `cmacs-gowl-gabbrev-enable`, `M-x cmacs-gowl-gabbrev-toggle` |
| stickers | loaded | `cmacs-gowl-stickers.el` | `(setopt cmacs-gowl-stickers-enabled nil)` |
| emoji | loaded | `cmacs-gowl-emoji.el` | `(setopt cmacs-gowl-emoji-enabled nil)` |
| tag transitions (17) | all loaded | `cmacs-gowl.el` | `cmacs-gowl-tag-transition` |
| hotkey | opt-in | `cmacs-gowl-hotkey.el` | `cmacs-gowl-hotkey-enable`, `cmacs-gowl-hotkey-start` / `-stop` |
| broadcast | opt-in | `cmacs-gowl-broadcast.el` | `cmacs-gowl-broadcast-enable`, `cmacs-gowl-broadcast-start` / `-stop` |
| macro | opt-in (first use loads) | `cmacs-gowl-macro.el` | `cmacs-gowl-macro-ensure`, `cmacs-gowl-macro-disable` |
| inputremap | opt-in, no rules shipped | `cmacs-gowl-input-remap.el` | `cmacs-gowl-input-remap-enable` / `-disable` |
| scratchpad | loaded (reached by name) | `cmacs-gowl.el` | Super+s |

## floatdesk -- floating desktops per tag

- A workspace becomes a floating desktop (title bars, minimize, edge snap, dock) only when switched: Super+w, or the layout cycle's `desktop`. State persists in `$XDG_STATE_HOME/gowl/floatdesk.yaml`; one that is present but unparsable is moved aside to `floatdesk.yaml.bad-<time>`; one from a newer gowl or one that cannot be read right now stays in place and nothing is saved that session -- never saved over either way.
- Options: `cmacs-gowl-floatdesk-default-floating` (`saved`/t/nil), `-width-pct`, `-height-pct`, `-cascade`, `-titlebars`, `-snap-threshold`, `-dock`, `-dock-position`, `-dock-autohide`, `-dock-pins`, `-terminal`.
- Commands: `cmacs-gowl-floatdesk-toggle`, `-on`, `-off`, `-minimize`, `-restore`, `-maximize`, `-snap` (`left`/`right`/`max`), `-dock-pin`, `-dock-apps`, `-status`. emacsctl: `compositor floatdesk ARGS`.

```elisp
(setopt cmacs-gowl-floatdesk-dock-pins '("librewolf" "gst")
        cmacs-gowl-floatdesk-dock-autohide t)
```

## hotkey -- AutoHotkey in the compositor

- Keys decided in `filter_key` before binds. Elisp hotkeys run on the main thread a moment after the key; Elisp contexts are evaluated on focus/title change, never while a key is decided.
- Define: `cmacs-gowl-hotkey-define KEY FUNCTION &rest PLIST` (`:id`, `:do`, `:context`, `:when`, `:description`, ...), `cmacs-gowl-hotkey-define-context NAME PREDICATE`, `cmacs-gowl-hotkey-undefine`. Data form: `cmacs-gowl-hotkey-definitions`, `-remaps`, `-hotstrings`, `-scripts`.
- Notation: AHK (`#` Super, `!` Alt, `^` Ctrl, `+` Shift; `"CapsLock & j"`, `"F13 UP"`) or gowl (`"Super+Alt+c"`).
- Suspend: `cmacs-gowl-hotkey-suspend-key` (Super+Shift+Pause). Hooks: `cmacs-gowl-hotkey-fired-functions`, `-fault-functions`.
- Locked session: nothing is typed -- `send:`/mouse actions from timers, `lock` hooks or `gowl_hotkey_send` are skipped/refused (`the session is locked`); the lock, `hotkey-cancel` and disabling the module release keys a Send still holds.
- Cookbook (tested, must stay in sync with the manual): `etc/cmacs/examples/gowl-hotkey-examples.el`.
- MCP: `gowl_hotkey_add`, `gowl_hotkey_remove`, `gowl_hotkey_set`, `gowl_hotkey_list`, `gowl_hotkey_status`, `gowl_hotkey_history`, `gowl_hotkey_fire`, `gowl_hotkey_send`. Privileged (named, never via `*`): `gowl_hotkey_send` (types into the focused window), `gowl_hotkey_history` (the last 64 real keys, passwords included), `gowl_hotkey_add` (a lasting bind to `send:`/`shell:`). `gowl_hotkey_fire` is not: it only runs a hotkey already defined.

```elisp
(setopt cmacs-gowl-hotkey-enable t)
(with-eval-after-load 'cmacs-gowl-hotkey
  (cmacs-gowl-hotkey-define-context "browser"
    (lambda (window) (member (alist-get 'app-id window) '("librewolf" "firefox"))))
  (cmacs-gowl-hotkey-define "^+o"
    (lambda () (cmacs-gsurf-open-url (gowl-clipboard-get)))
    :context "browser"
    :do '((:send "^l^c{Esc}") (:sleep 150))
    :description "Page into gsurf"))
```

## broadcast -- multibox key broadcasting

- Teams of slots (windows) and rules (which keys go where). Toggle `cmacs-gowl-broadcast-toggle-key` (Super+b), panic `cmacs-gowl-broadcast-panic-key` (Super+Shift+b). X11 targets need X focus moved and confirmed per key.
- Define: `cmacs-gowl-broadcast-define-team NAME :slots :groups`, `cmacs-gowl-broadcast-define-rule NAME :team :keys :targets ...`; data: `cmacs-gowl-broadcast-teams`, `-rules`. Inspect: `cmacs-gowl-broadcast-show`.
- Examples use EverQuest (`eqgame.exe`) only.
- MCP: `gowl_broadcast_status`, `_list`, `_set`, `_add_team`, `_add_rule`, `_remove`, `_assign`, `_focus_slot`.

```elisp
(setopt cmacs-gowl-broadcast-enable t)
(with-eval-after-load 'cmacs-gowl-broadcast
  (cmacs-gowl-broadcast-define-team "eq"
    :slots '((tank   :match (app-id "eqgame.exe") :focus-key "Super+F1")
             (cleric :match (app-id "eqgame.exe") :focus-key "Super+F2")))
  (cmacs-gowl-broadcast-define-rule "follow"
    :team "eq" :when '(focused-slot "tank")
    :keys '("1-9" w a s d space) :targets 'all-other))
```

## gabbrev -- espanso-compatible text expansion

- `;today`, `;now`, `;shrug`, ... in any window. Emacs frames are excluded (Emacs expands itself; `cmacs-gowl-gabbrev-emacs-mode`). Pastes are marked transient, so clipboard history skips them.
- Config: `cmacs-gowl-gabbrev-define TRIGGER REPLACEMENT &rest PROPS` (`:word`, `:propagate-case`, `:filter`, `:vars`, ...), `cmacs-gowl-gabbrev-define-type` (Lisp variable types), `cmacs-gowl-gabbrev-espanso`, `-files`, `-options`, `-builtin`, `-matches`, `-module-settings`. Search key `cmacs-gowl-gabbrev-search-key` (Super+Alt+e).
- Commands: `cmacs-gowl-gabbrev-list`, `-reload`, `-stats`, `-learn`, `-suggestions`.

```elisp
(with-eval-after-load 'cmacs-gowl-gabbrev
  (cmacs-gowl-gabbrev-define ";sig" "Best,\nZach")
  (cmacs-gowl-gabbrev-define "teh" "the" :word t :propagate-case t)
  (cmacs-gowl-gabbrev-define ";todos"
    (lambda (_ctx) (format "%d TODOs" (length (org-map-entries t "TODO=\"TODO\"" 'agenda))))))
```

## Tag transitions

- 17 modules (cube, slide, fade, zoom, iris, flip, pagecurl, carousel, sphere, burn, ripple, pixelate, glitch, melt, shatter, explode, implode), all loaded; `random` (default) or `none`.
- `(setopt cmacs-gowl-tag-transition 'cube)`; `cmacs-gowl-set-tag-transition`, `cmacs-gowl-cycle-tag-transition` (Super+:); DEFUNs `gowl-set-tag-transition`, `gowl-tag-transition`, `gowl-tag-transitions`.

## Stickers and emoji

- Super+space menu prefixes: `;` searches stickers, `:` searches emoji. Direct keys: `cmacs-gowl-stickers-key` (Super+semicolon), `cmacs-gowl-emoji-key` (Super+Ctrl+period). Rebinding (a restart, a toggle, a changed key) removes the key bound last time and any bind on the new key first, so no duplicates and no stale old key; switching the module off unbinds it.
- Paste vs copy-only rules: `cmacs-gowl-stickers-paste-mode`, `-copy-only-apps`, `-copy-only-apps-extra`, `-paste-apps`; `cmacs-gowl-stickers-deny-app` / `-allow-app` / `-rule-test`. Emoji: `cmacs-gowl-emoji-skin-tone`, `-paste-mode`, `-custom-file` (`~/.config/gowl/emoji.yaml`), `cmacs-gowl-emoji-doctor`.
- In Emacs: `M-x cmacs-stickers` (manager), `cmacs-stickers-pick`, `cmacs-stickers-import`, `cmacs-emoji-insert`. Manager keys: `RET` insert, `p` paste, `w` copy, `i` import, `e` export, `c`/`C` new pack/collection, `a`/`A` add files/clipboard image, `t` tag, `d` trash, `g r` re-read, `?` help. `n`, `N` and `g` stay Evil's (the map is promoted over normal state).
- Clipboard forms of a sticker: its own type, a PNG twin, and the file as a document-portal FileTransfer key (`application/vnd.portal.filetransfer`, libgowl `gowl_file_transfer_start()`), so Flatpak apps get the real file; a bare `text/uri-list` only when no portal is reachable (a Flatpak app attaches an empty file from that). Never both.
- MCP: `sticker_search`, `sticker_collections`, `sticker_import`, `emoji_search`. Agents never paste or insert.

## Text fields of other windows

- `cmacs-gowl-edit-field` (Super+Ctrl+e, `cmacs-gowl-edit-field-key`): edit the focused window's field in a floating Emacs frame; writes back on finish. Reads over text-input-v3, falling back to the clipboard (`cmacs-gowl-edit-field-fallback`).
- `cmacs-gowl-ai-field` (Super+Ctrl+a, `cmacs-gowl-ai-field-key`): run a cmacs-ai action on the field, no frame. Actions `cmacs-gowl-ai-field-actions` (proofread, rewrite, shorten, formal, friendly, translate, custom); direct chords `cmacs-gowl-ai-field-action-keys`; model `cmacs-gowl-ai-field-provider` / `-model`.
- Deny list `cmacs-gowl-edit-field-deny` (password managers, lock) plus `cmacs-redact-window` are checked before any text leaves. Both keys are bound at compositor start (`cmacs-gowl-edit-field-setup`, `cmacs-gowl-ai-field-setup`). DEFUNs: `gowl-text-field-read`, `gowl-text-field-replace`.
- `window.set_above` (gowl 0.8.0, "always on top": a floating window above every other floating one, under bars/fullscreen/lock) is gowl's own and works unchanged under `--gowl`; refused for embedded windows. Rig test `above-stays-over-a-focused-window`.
- `window.selection` on the gowl socket (the selected text of the focused field, for a program outside Emacs) is **cmacs's** under `--gowl`: `cmacs/gowl/cmacs-gowl-textfield.c` replaces gowl's method, defers the reply, and asks `cmacs-gowl-selection-authorize` (`lisp/cmacs/cmacs-gowl-selection.el`) on the main thread -- the deny list, Emacs's own frames, an open edit-field session, `cmacs-redact-window` (caller treated as a model), and `cmacs-gowl-selection-enabled`. Then it reads over text-input-v3, refuses password/PIN/hidden/sensitive fields in C, and sends only the selected span (same JSON as gowl's). Undecided requests error after 5 s. DEFUNs: `gowl-ipc-selection-read`, `gowl-ipc-selection-refuse` -- only the authorize function calls them.

```elisp
(setopt cmacs-gowl-ai-field-action-keys '(("Super+Ctrl+g" . proofread)))
```

## Macros

- Crispy C macros and Elisp macros run by name from keys, `gowl-msg macro-run NAME`, D-Bus, MCP, the remapper. Record/replay: Super+Alt+r / Super+Alt+Shift+r; voice Super+Alt+m; stop `cmacs-gowl-macro-stop-key` (Super+Alt+Escape).
- Elisp: `cmacs-gowl-macro-define NAME FUNCTION`, `cmacs-gowl-macro-run`, `cmacs-gowl-macro-bind KEY NAME &rest ARGS` (removes KEY's existing binds first), `cmacs-gowl-macro-definitions`, `cmacs-gowl-macro-directory`, hook `cmacs-gowl-macro-fault-functions`.
- MCP: `gowl_macro_run`, `_list`, `_status`, `_stop`, `_record`, `_voice_match`, `_voice_status`. emacsctl: `compositor macro NAME ARGS`.
- A run that ends however it ends (stop, fault, module off) releases buttons its `gowl_macro_button_state` down left held; a button-up still plays while locked (nothing new is pressed). Triggers come back when the module is re-enabled.

```elisp
(cmacs-gowl-macro-define "browser"
  (lambda (&rest _)
    (cmacs-gowl-macro-run "focus-or-launch" "app-id:librewolf" "librewolf")))
(cmacs-gowl-macro-bind "Super+Alt+w" "browser")
```

## Input remap (per device)

- Remap a specific keyboard/pointer/pad (pedals, macro pads) before binds. Super+Escape on a claimed keyboard always escapes.
- `M-x cmacs-gowl-input-remap-identify` (press the device; a `:match` lands on the kill ring), `cmacs-gowl-input-remap-devices`, `cmacs-gowl-input-remap-define NAME :match :map :unmatched :log`, data `cmacs-gowl-input-remap-rules`, `-remove`, `-status`.

```elisp
(with-eval-after-load 'cmacs-gowl
  (cmacs-gowl-input-remap-define "pedals"
    :match '(:id "1a86:e026" :type keyboard)
    :unmatched 'drop
    :map '((KEY_A . (button middle))
           (KEY_B . (key "Super+9")))))
```

## Scratchpad

- Bottom slide-up panel of windows. Super+s toggle, Super+Alt+s add focused, Super+Ctrl+s remove. Elisp: `cmacs-gowl-scratchpad-toggle`, `-add`, `-remove`; size `cmacs-gowl-scratchpad-width-pct`, `-height-pct`, `-gap`. DEFUN `gowl-scratchpad-toggle`.

## Switcher, hints, menu card, magnifier

- `M-x cmacs-gowl-switch-window` (`lisp/cmacs/cmacs-gowl-switcher.el`): `completing-read` over the windows with the switcher strip as preview. It opens the strip with the command `switcher preview`, which claims no keys (they reach the minibuffer); a plain `switcher` is modal. `switcher-list` answers one `INDEX TAB APP-ID TAB TITLE` line per card; `switcher-select N`, `switcher-close [cancel]`.
- A swallowed terminal stays on no tag until its program exits: `show_client` (dock, switcher, hints) goes to the program instead, IPC `window.focus` refuses it, and tag setters only change the tags it returns to. A pin (sticky floating) shows a window on every tag only while it is not minimized, swallowed or fullscreen.
- Window rules are edge-triggered after the map: a title change acts only when it changes which rule matches (the old rule's flags come off, the new rule applies once); the same rule matching again re-applies nothing.
- Staged (agent), swallowed and hidden-overlay windows never get a switcher card (even with `switcher-all-tags`) and are not in the Super+space menu's window list; a menu window row runs `focus-client id:N` (views its tag). Window, tray and clipboard rows are never kept in the menu's Recent.
- While the menu card, hints, switcher (not a preview) or expo is up it holds the keyboard over a shortcuts-inhibiting window (`gowl_compositor_set_keyboard_modal()`). They swallow only the key releases whose press they took.
- Hints: `q` cancels only when no label uses it. Magnifier: the point under the pointer shows itself, so clicks land on what is drawn.

## Wallpaper, backdrops, screensaver

- Static: `gowl-set-wallpaper IMAGE-PATH [MODE]`, per output `gowl-set-output-wallpaper`, defcustom `cmacs-gowl-wallpaper-outputs`.
- Window backdrop (rain, snow, leaves, fizz, water, glass, blur, ...): `cmacs-gowl-backdrop`, `cmacs-gowl-cycle-backdrop` (Super+Shift+apostrophe), per-effect `cmacs-gowl-set-rain` etc.
- Animated libregnum wallpaper (out-of-process renderer): `cmacs-screensaver-set-wallpaper NAME`, `cmacs-screensaver-stop-wallpaper`, `cmacs-screensaver-status`; configs `cmacs-screensaver-configs`. MCP: `screensaver_set_wallpaper`, `screensaver_status`, `screensaver_list_configs`, `screensaver_pause`, `screensaver_resume`, `screensaver_stop_wallpaper`.

```json
{"tool": "screensaver_set_wallpaper", "arguments": {"config": "blackhole-warm"}}
{"tool": "gowl_macro_run", "arguments": {"name": "browser"}}
```

## Read more

- `doc_org/cmacs/gowl.org` (Per-device input remapping, Input broadcasting, Macros, Hotkeys, Floating desktop, Text expansion), `doc_org/cmacs/cmacs-gowl-edit-field.org`, `doc_org/cmacs/cmacs-gowl-ai-field.org`, `doc_org/cmacs/stickers.org`, `doc_org/cmacs/emoji.org`
- `deps/gowl/docs/{modules,floatdesk,hotkey,broadcast,gabbrev,transitions,macros,input-remap,text-field,stickers,emoji}.org`
- `etc/cmacs/examples/gowl-hotkey-examples.el`
- Skill **gowl-msg** for driving the same modules over the IPC socket
