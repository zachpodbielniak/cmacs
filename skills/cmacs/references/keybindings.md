# cmacs key bindings

The cmacs-specific keys an agent should know: compositor (Super) binds installed under `cmacs --gowl`, and the global Emacs prefixes cmacs adds.

## Reading the live table (do this before claiming a key)

- Compositor binds are gowl's table, not an Emacs keymap. First match wins; every installer removes the old bind before adding (`gowl-remove-keybind` then `gowl-add-keybind`), so the LAST install wins. Defaults are skipped when `cmacs-gowl-default-keybindings` is nil.
- Live list: MCP `gowl_list_keybinds`, `./src/emacsctl compositor keybinds`, or `(gowl-list-keybinds)` (alists: key, action, arg, desc). On screen: Super+/ (`cmacs-gowl-describe-keybinds`), Super+? (menu "Keybindings").
- Emacs side: `describe-keymap` on `cmacs-voice-map`, `cmacs-lrg-3d-mode-map`; `C-h k`.
- Never fire a key at the live session to test it. `gowl-run-keybind` / `emacsctl compositor run-keybind` RUNS the action -- only do that when the user asked for the action.

## Compositor defaults (`cmacs-gowl--install-default-keybinds`, `lisp/cmacs/cmacs-gowl.el`)

| Key | Action | Subsystem |
|---|---|---|
| Super+Return / Super+p / Super+Shift+p | spawn terminal / launcher / run (`cmacs-gowl-terminal-command`, `-menu-command`, `-run-command`) | gowl |
| Super+Shift+c | close window | gowl |
| Super+j / Super+k | focus next / previous in stack | gowl |
| Super+Shift+j / Super+Shift+k | move window in stack | gowl |
| Super+q | label windows, press a letter to focus (`hints`) | gowl |
| Super+h / Super+l | shrink / grow master | gowl |
| Super+i / Super+d | more / fewer masters | gowl |
| Super+Shift+Return | promote to master | gowl |
| Super+t / Super+m / Super+Shift+m | tile / monocle / tabbed layout | gowl |
| Super+f / Super+Shift+f | fullscreen / float this window | gowl |
| Super+Alt+b / Super+Ctrl+Alt+b | this / all floating windows behind the tiling | gowl |
| Super+Shift+comma / Super+Shift+period | previous / next layout on this tag | gowl |
| Super+Tab / Super+Shift+Tab | window switcher next / previous (installed after `cycle-layout`, so it wins) | gowl switcher |
| Super+bracketleft / bracketright | scroll columns (scrolling layout) | gowl |
| Super+v / Super+Shift+v | vertical / horizontal split | gowl |
| Super+1..9 | view tag N (bitmask `1<<(N-1)`) | gowl |
| Super+Shift+1..9 | move window to tag N | gowl |
| Super+Ctrl+1..9 | toggle tag N in view | gowl |
| Super+Shift+Ctrl+1..9 | toggle tag N on window | gowl |
| Super+0 / Super+Shift+0 | view all / tag window to all (mask 511) | gowl |
| Super+comma / Super+period | focus previous / next monitor | gowl |
| Super+Ctrl+Shift+comma / period | move window to previous / next monitor | gowl |
| Super+grave | overview of every tag (`expo`) | gowl expo |
| Super+Shift+s / Super+Print / Print | screenshot region / window / screen | gowl screenshot |
| Super+Alt+Shift+s | OCR a region to the clipboard | gowl screenshot |
| Super+Alt+c | pick a colour (#rrggbb to clipboard) | gowl screenshot |
| Super+Alt+r / Super+Alt+Shift+r | record / replay a macro (`cmacs-gowl-macro-record`, `-replay`) | macro |
| Super+Alt+m | say a macro's name (`cmacs-gowl-macro-voice`) | macro |
| Super+Alt+v | clipboard history (menu) | gowl menu |
| Super+s / Super+Alt+s / Super+Ctrl+s | scratchpad toggle / add / remove | scratchpad |
| Super+w | this workspace: floating desktop / tiling | floatdesk |
| Super+n / Super+Shift+n | minimize / restore last (floating desktops) | floatdesk |
| Super+Shift+w | dock: all applications | floatdesk |
| Super+Ctrl+h/j/k/l | focus left / down / up / right | gowl |
| Super+Ctrl+u / Super+Ctrl+Tab | focus urgent / previous window | gowl |
| Super+Shift+t | pin (sticky) window | gowl |
| Super+Ctrl+o | screens off | gowl |
| Super+g | confine pointer to window (escape: Super+Ctrl+Escape) | gowl |
| Super+r | resize mode (h/l mfact, j/k nmaster, Escape/Return leave); `cmacs-gowl-resize-mode` | gowl |
| Super+Shift+apostrophe (Super+") | cycle window backdrop (`cmacs-gowl-cycle-backdrop`) | gowl fx |
| Super+Shift+semicolon (Super+:) | cycle tag transition (`cmacs-gowl-cycle-tag-transition`) | transitions |
| Super+Shift+l | lock session | gowl-lock |
| Super+Shift+q | end the session (`cmacs-gowl-quit`; asks about unsaved work first) | elisp |
| Super+Shift+r | reload gowl config (`cmacs-gowl-reload-config`; Lisp's binds, rules and options stay on top) | elisp |
| Super+Shift+slash (Super+?) | menu: every keybinding | gowl menu |
| Super+slash | `cmacs-gowl-describe-keybinds` cheatsheet buffer | cmacs-gowl |
| Super+Escape | `cmacs-gowl-menu` control surface (power, audio, network) | cmacs-gowl-menu |
| Super+space | on-screen menu; type `;` for stickers, `:` for emoji | gowl menu |
| Super+Shift+space | menu including programs on $PATH | gowl menu |
| Super+Alt+space | menu: applications | gowl menu |
| XF86Audio* / XF86MonBrightness* | volume, mic, media, brightness with OSD (`cmacs-gowl-media-keybinds`; off via `cmacs-gowl-media-keybindings`) | cmacs-gowl-media |

## Keys bound by cmacs subsystems at compositor start (each a defcustom; nil = unbound)

| Key | Command | Defcustom | Source |
|---|---|---|---|
| Super+Ctrl+z | `cmacs-brigade-undo` (undo last agent action; list: `M-x cmacs-brigade-actions`) | `cmacs-brigade-undo-key` | `lisp/cmacs/cmacs-brigade-undo.el` |
| Super+Ctrl+c | `cmacs-context-menu` (switch context) | `cmacs-context-key` | `lisp/cmacs/cmacs-context.el` |
| Super+Ctrl+e | `cmacs-gowl-edit-field` (edit focused text field in Emacs) | `cmacs-gowl-edit-field-key` | `lisp/cmacs/cmacs-gowl-edit-field.el` |
| Super+Ctrl+a | `cmacs-gowl-ai-field` (AI action on focused field) | `cmacs-gowl-ai-field-key`; more via `cmacs-gowl-ai-field-action-keys` | `lisp/cmacs/cmacs-gowl-ai-field.el` |
| Super+semicolon | menu filtered to stickers (`menu-filter ;`) | `cmacs-gowl-stickers-key` | `lisp/cmacs/cmacs-gowl-stickers.el` |
| Super+Ctrl+period | menu filtered to emoji (`menu-filter :`) | `cmacs-gowl-emoji-key` | `lisp/cmacs/cmacs-gowl-emoji.el` |
| Super+Alt+e | gabbrev: expand what was typed (`gabbrev-search`) | `cmacs-gowl-gabbrev-search-key` | `lisp/cmacs/cmacs-gowl-gabbrev.el` |
| Super+e | bar ai-rewrite panel on the selection | `cmacs-gowl-bar-rewrite-keybind` | `lisp/cmacs/cmacs-gowl-bar-widgets.el` |

Module keys (only while the opt-in module is loaded):

| Key | Does | Defcustom | Source |
|---|---|---|---|
| Super+b / Super+Shift+b | broadcast on/off / panic off + release keys | `cmacs-gowl-broadcast-toggle-key`, `-panic-key` | `lisp/cmacs/cmacs-gowl-broadcast.el` |
| Super+Shift+Pause | suspend / resume all hotkeys | `cmacs-gowl-hotkey-suspend-key` | `lisp/cmacs/cmacs-gowl-hotkey.el` |
| Super+Alt+Escape | stop every running macro (consumed only while one runs) | `cmacs-gowl-macro-stop-key` | `lisp/cmacs/cmacs-gowl-macro.el` |

## Compositor escape hatches (built into gowl, not binds; never inhibited)

| Key | Does | Source |
|---|---|---|
| Super+Escape | while InputCapture (deskflow) holds input: break out; also always reaches the escape through a claimed (remapped) keyboard | `deps/gowl/docs/architecture.org`, `deps/gowl/docs/input-remap.org` |
| Super+Shift+Escape | stop an input recording (framed red screen) | `doc_org/cmacs/gowl.org` (Input Recording) |
| Super+Ctrl+Escape | release pointer confinement (`pointer-confine-escape`) | `deps/gowl/docs/architecture.org` |

## Emacs-side bindings

| Key | Command | Subsystem | Source |
|---|---|---|---|
| C-c v r / R | `cmacs-audio-record-to-file` / `cmacs-audio-finish-recording` | audio | `lisp/cmacs/cmacs-audio.el` |
| C-c v p / x | `cmacs-audio-play-file` / `cmacs-audio-stop-all` | audio | `lisp/cmacs/cmacs-audio.el` |
| C-c v d | `cmacs-whisper-dictate` | whisper | `lisp/cmacs/cmacs-whisper-dictate.el` |
| C-c v s / S | `cmacs-piper-speak-region` / `cmacs-piper-stop` | piper | `lisp/cmacs/cmacs-piper.el` |
| C-c v t / T | `cmacs-transcribe-realtime` / `-specific` | live transcript | `lisp/cmacs/cmacs-transcribe-realtime.el` |
| C-c v l / j | `cmacs-voice-loop-mode` / `cmacs-voice-loop-listen-now` | voice loop | `lisp/cmacs/cmacs-voice-loop.el` |
| C-c v v / ? | `cmacs-voice-command` / `cmacs-voice-commands-help` | voice commands | `lisp/cmacs/cmacs-voice-commands.el` |
| C-c v , | `cmacs-speech` (after cmacs-audio loads) | sherpa speech | `lisp/cmacs/cmacs-speech-ui.el` |
| C-c v c, C-c v t, C-c v s, C-c v l | dictate / stop speaking / voice loop -- in `cmacs-ai-voice-mode-map` only | ai voice chat | `lisp/cmacs/cmacs-ai-voice.el` |
| C-<escape> | `cmacs-gowl-focus-send-escape-to-embed` (under --gowl) | gowl focus | `lisp/cmacs/cmacs-gowl-focus.el` |
| C-c 3 a / e / ? | arrangement / environment / describe | lrg 3D (`cmacs-lrg-3d-mode-map`) | `lisp/cmacs/cmacs-lrg-3d.el` |
| C-c 3 0 + - arrows | camera reset / zoom / orbit | lrg 3D | `lisp/cmacs/cmacs-lrg-3d.el` |
| C-c 3 f / 2 / p / u / U | focus / maximize / pin / unpin / unpin all windows | lrg 3D | `lisp/cmacs/cmacs-lrg-3d.el` |
| C-c 3 w / W | cockpit wall set / clear | lrg 3D | `lisp/cmacs/cmacs-lrg-3d.el` |
| C-c 3 m / SPC / o / r / g | 3D workspaces mode / toggle / overview / rotate / refresh | lrg 3D | `lisp/cmacs/cmacs-lrg-3d.el` |

Focus redirect: while an embedded Wayland client has focus, `cmacs-gowl-prefix-keys` (C-x, C-c, C-g, C-h, M-x, C-Escape by default) are redirected to Emacs (`cmacs-gowl-focus-apply-prefix-keys` after changing it); the redirect is popped when the command the prefix started finishes -- keys typed into a minibuffer it opened stay in Emacs, and aborting that minibuffer pops it. The redirect (and sticky ESC) also works while the embed holds a keyboard-shortcuts inhibitor (a VM console, an RDP/VNC viewer, a browser using Keyboard Lock): the embedder's key intercept runs outside the inhibitor, only gowl's own binds are suppressed by it. C-Escape forwards a real Escape to the embed through `gowl-send-key`, which takes the XKB keycode (evdev + 8; Escape is 9).

## Examples

```elisp
;;; -*- lexical-binding: t; -*-
;; Move the context switcher and drop the gabbrev search key
(setopt cmacs-context-key "Super+Ctrl+x"
        cmacs-gowl-gabbrev-search-key nil)

;; Add a compositor bind that runs Elisp, replacing any older bind
(with-eval-after-load 'cmacs-gowl
  (add-hook 'cmacs-gowl-mode-hook
            (lambda ()
              (ignore-errors (gowl-remove-keybind "Super+Alt+o"))
              (gowl-add-keybind "Super+Alt+o" 'custom "(org-agenda nil \"a\")"
                                "Org agenda"))))
```

```bash
./src/emacsctl compositor keybinds                # read-only: the live table
```

```json
{"tool": "gowl_list_keybinds", "arguments": {}}
```

## Read more

- `lisp/cmacs/cmacs-gowl.el` (`cmacs-gowl--install-default-keybinds`, `cmacs-gowl-default-keybindings` docstring)
- `doc_org/cmacs/gowl.org` (Restored keybindings, Key modes), `deps/gowl/docs/configuration.org`, `deps/gowl/docs/input-capture.org`
- Skill **gowl-msg** for `keybinds` / `run-keybind` over the IPC socket
