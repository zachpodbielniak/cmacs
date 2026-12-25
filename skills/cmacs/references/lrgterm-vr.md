# lrgterm and lrgvr: Emacs rendered by libregnum (2D, 3D, VR)

Run, inspect and steer the `output_lrg` display backend (`emacs --lrg`) and its OpenXR presentation mode (`--lrg=3dvr`).

For headset setup, SteamOS and controllers on the Steam Frame, load the separate **`skill-steam-frame`** skill. For engine internals, load **`skill-libregnum`**.

## What it is

- `output_lrg` is a third display backend, a peer of tty and pgtk. libregnum/graylib/raylib draw the whole Emacs UI. On these frames `(window-system)` returns `lrg`. Build flag: `--with-cmacs-lrgterm` (needs libregnum and glib).
- `lrgvr` (`--with-cmacs-lrgvr`, in the default set, needs `openxr-devel`) is not a separate backend. It shows the 3D scene in a headset. Redisplay still refreshes the panel textures, and the scene is drawn once per eye.
- The backend is opt-in. A plain `emacs` still starts pgtk.

## Launching

```sh
./src/emacs --lrg                           # == --lrg=2d, flat and pixel-exact
./src/emacs --lrg=3d                        # one floating panel, void backdrop
./src/emacs --lrg=3d:per-window:workshop    # MODE[:ARRANGEMENT][:ENVIRONMENT]
./src/emacs --lrg=3dvr:per-window:workshop  # same SPEC tail, in the headset
just steam-vr-shortcut                      # adds "Emacs VR" to the Steam library
```

- Arrangements: `single-panel`, `per-window`, `free`, `carousel`, `grid`, `stack`. Environments: `void`, `workshop`, `cockpit`, `sky`, `studio`.
- Prefer `just run` to bare `src/emacs`, because it exports the libregnum library and typelib paths.
- `emacsclient --lrg=3d:per-window:workshop` spawns a matching frame.
- Without an OpenXR runtime or headset, `3dvr` falls back to a desktop 3D frame and prints the reason on stderr.
- Launching a GUI frame opens a window on the user's session. Do it only when the user asks.

## 3D runtime control (`cmacs-lrg-3d-mode`, prefix `C-c 3`)

| Key | Command |
|---|---|
| `C-c 3 a` / `e` | `cmacs-lrg-set-arrangement` / `cmacs-lrg-set-environment` |
| `C-c 3 ?` | `cmacs-lrg-3d-describe` |
| `C-c 3 0`, `+`/`-`, arrows | `cmacs-lrg-camera-reset`, `-zoom-in`/`-out`, `-orbit-{left,right,up,down}` |
| `C-c 3 f` | `cmacs-lrg-focus-window`: fly the camera to the selected window's panel |
| `C-c 3 2` | `cmacs-lrg-maximize-window`: flat 2D view (`C-c 3 0` returns to 3D) |
| `C-c 3 p` / `u` / `U` | `cmacs-lrg-pin-window` / `-unpin-window` / `-unpin-all` |
| `C-c 3 w` / `W` | `cmacs-lrg-place-wall` / `-clear-wall`: put a 3D buffer such as the globe on the cockpit wall |

- `cmacs-lrg-3d-focus-follow-flies-camera`: when non-nil, selecting a window also flies the camera to it.
- Workspace carousel: with persp-mode workspaces, `cmacs-lrg-3d-workspaces-mode` (`C-c 3 m`) shows every workspace as a panel. It turns on by itself when `cmacs-lrg-3d-workspaces-auto` is non-nil. Set `cmacs-lrg-3d-workspaces-live` to nil to refresh panels only on switch.
- Ctrl+double-left-click a panel to focus it, or to switch to that workspace.

## MCP / emacsctl tools

All `lrgterm_*` tools take no arguments. They need a live lrg frame.

| Tool | Does |
|---|---|
| `lrgterm_frame_info` | Pixel/char size, font, monitor |
| `lrgterm_render_stats` | Frame count, visibility, focus, colour depth |
| `lrgterm_dump_screen` | PNG of exactly what the backend drew, returned as an image. Your eyes |
| `lrgterm_force_redraw` | Full redraw and present |
| `lrgterm_3d_state` | Render mode, arrangement, environment |
| `lrgterm_3d_cycle_arrangement` / `_cycle_environment` | single, per-window, free, carousel, grid, stack / void, workshop, cockpit, sky, studio |
| `lrgterm_3d_camera_orbit` | Orbit the camera around the panels |
| `lrgterm_3d_focus_selected` / `_pin_selected` / `_unpin_all` | Like `C-c 3 f` / `p` / `U` |

Loop for visual debugging: change state, call `lrgterm_force_redraw`, call `lrgterm_dump_screen`, look at the image, repeat. The Lisp oracle is `(lrg-capture-screen FILE &optional FRAME)`.

```json
{"name": "lrgterm_3d_state", "arguments": {}}
{"name": "lrgterm_dump_screen", "arguments": {}}
```

```sh
emacsctl tool lrgterm 3d-state       # read-only tools only: the destructive ones are MCP-only
emacsctl tool lrgterm render-stats
```

Other DEFUNs: `lrg-create-frame`, `lrg-display-pixel-size`, `lrg-set-clipboard` / `lrg-get-clipboard`, `lrg-clipboard-types` / `lrg-get-clipboard-data`, `cmacs-lrgterm-input-method-state`.

## Typing and the clipboard (`cmacs-lrg-input.el`)

- **Input methods** (Wayland, `cmacs-lrg-input-method`, on by default): the preedit shows in an overlay at point, finished text arrives as typed characters. They are offered only where keys are text: `cmacs-lrg-input-method-wanted-p`, tuned with `cmacs-lrg-input-method-evil-states`, `cmacs-lrg-input-method-read-only-modes` (terminals) and the hook `cmacs-lrg-input-method-functions` (nil from any function keeps it off). `M-: (cmacs-lrgterm-input-method-state)` tells why nothing happens: `:available`, `:wanted`, `:enabled`.
- **Clipboard**: text both ways; on Wayland also pictures in (`yank-media`, `TARGETS`). A read waits at most `cmacs-lrg-clipboard-timeout` seconds and takes at most `cmacs-lrg-clipboard-max-bytes`. No PRIMARY.
- `C-` / `M-` chords use the keyboard layout's character. On a scaled output text is not enlarged: choose a larger font.

## VR (`--lrg=3dvr`)

- Move a running 3D frame into the headset with `M-x cmacs-lrg-vr-start` (or `(cmacs-lrg-vr-start FRAME)` from Lisp), and back with `M-x cmacs-lrg-vr-stop`.
- `cmacs-lrg-vr-describe` reports the runtime, headset, session state, refresh rate and the controller profiles the runtime bound. `cmacs-lrg-vr-status` returns a plist that includes `:hand-tracking :hand-aim :left-hand :right-hand`.
- Controllers: the right hand points and acts. The left hand moves the viewer and acts as the modifier layer: left trigger is Shift, bumper is Meta, both together are Control.
- A tap is told from a hold by `cmacs-lrg-vr-hold-seconds` (0.35).
- Button events: `<vr-a>`, `<vr-b>`, `<vr-x>`, `<vr-y>`, `<vr-menu>`, `<vr-view>`, `<vr-bumper>`. A shows the in-world keyboard (hold to dictate), B is escape, Y is `M-x` (hold for a voice command).
- The D-pad sends arrow keys (`cmacs-lrg-vr-dpad-arrows`). `cmacs-lrg-vr-controller-help` shows the full controller sheet.
- Scale and comfort: `cmacs-lrg-vr-scale` (m per unit), `C-c v +` / `C-c v -`, `cmacs-lrg-vr-snap-degrees`, `cmacs-lrg-vr-move-speed`.

**Tracked hands** (OpenXR `XR_EXT_hand_tracking`). A hand takes over the laser when its controller is put down. Turn hand input off with `cmacs-lrg-vr-hand-tracking`; draw the joints with `cmacs-lrg-vr-show-hand-joints`.

| Gesture | Result |
|---|---|
| Quick pinch on a panel | `mouse-1` at the laser |
| Pinch and hold still (0.45 s) | `mouse-1` held: drag-select, scroll bar, globe orbit |
| Pinch and move on a panel | Scroll |
| Pinch on empty space and move / let go quickly | Pull the world / `<vr-hand-left-pinch>`, `<vr-hand-right-pinch>` |
| Both hands pinch on empty space and stretch | Rescale the world, then `<vr-hand-zoom-in>` / `<vr-hand-zoom-out>` |
| Palm up 0.3 s / turned back | `<vr-hand-left-palm-up>` (quick menu), `<vr-hand-right-palm-up>` (keyboard) / `...-palm-down` |

- Continuous manipulation is classified in C at frame rate by the shared classifier `cmacs/gesture/cmacs-hand-gesture.c`. Only discrete gestures reach Lisp.
- To test without a headset, run `cmacs-lrg-vr--simulate-hand-gestures` from ERT.

```elisp
;;; -*- lexical-binding: t; -*-
(with-eval-after-load 'cmacs-lrg-vr
  (setq cmacs-lrg-vr-hold-seconds 0.3)
  (keymap-global-set "<vr-hand-left-palm-up>" #'execute-extended-command))
```

**From a distrobox (Steam Frame / SteamOS):**
1. `just distrobox 44` builds in a Fedora box and links the host's `/opt/steamvr` into it.
2. `just steam-vr-shortcut` writes `~/bin/export/emacs-vr` and adds *Emacs VR* to Steam.
3. The log is `~/.local/state/cmacs/emacs-vr.log`.

Controllers deliver input only while the session is *focused*, so launch from Steam rather than from a shell.

**SpaceMouse in VR:** with `cmacs-spacemouse-mode` on, the cap flies the viewer: push to walk, twist to turn. See `devices.md`.

## Pitfalls

- Static scenes draw only on demand. If `lrgterm_dump_screen` looks stale, call `lrgterm_force_redraw` first.
- Text sharpness depends on the frame's own pixel size, so make the frame window larger for sharper panels.
- A Doom `doom-font` that the distrobox cannot find aborts UI setup, and the frame comes up white. `just distrobox` adds the host fonts.

## Read more

- `doc_org/cmacs/cmacs-lrgterm.org` (*Render modes*, *VR mode*, *Hand tracking*, *Running it from a distrobox*, *MCP tools*)
- `doc_org/cmacs/cmacs-lrgterm-3d-roadmap.org`
- `doc_org/cmacs/cmacs-spacemouse.org`
- `lisp/cmacs/cmacs-lrg-3d.el`, `cmacs-lrg-3d-workspaces.el`, `cmacs-lrg-vr.el`, `cmacs-lrg-vr-ui.el`, `cmacs-lrgterm-tools.el`, `cmacs-lrg-input.el`
