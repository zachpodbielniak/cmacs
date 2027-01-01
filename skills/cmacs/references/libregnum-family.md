# libregnum family: scenes, lrgeditor, lrgscript, GNU's Eye, screensavers

Drive cmacs's raylib/libregnum-backed buffers safely from MCP, `emacsctl` and Elisp. The display backends (`--lrg`, VR) are in `lrgterm-vr.md`.

Engine internals (LrgLevel/LrgNode, game modules, .rlevel format) belong to the separate **`skill-libregnum`** skill; headset work belongs to **`skill-steam-frame`**. This file covers only the cmacs side. `lrgldr`, `lrgeditor` and the other libregnum programs on `PATH` are installed by cmacs (`build-install.md`).

## Safety first

- A `--gowl` cmacs is the user's desktop. Tool bodies and `emacsctl eval` run on the compositor thread. Never loop, `mapatoms` or poll over them. Prefer the typed tools below to `eval`.
- Every tool marked destructive below changes what the user sees (camera, layers, wallpaper). Do it only when asked. Most record `:undo irreversible`, so `action_undo` cannot take it back.
- Screensaver wallpaper/lock runs in a child process. If it misbehaves, call `screensaver_restart`. Never kill a process by pattern.
- Gate code on the feature: `(when IS-CMACS-LIBREGNUM ...)`, or `(fboundp 'cmacs-gnuseye-fly-to)` and the like.

## Scene buffers (`cmacs-libregnum-mode`)

Each buffer owns a 3D scene that is rendered to an FBO and blitted over the window. The buffer text is a small YAML-ish description of the scene: its type, its source path and the camera.

| Command | What |
|---|---|
| `cmacs-libregnum-demo` | Empty scene (smoke test) |
| `cmacs-libregnum-project-tree` | Navigable 3D directory tree. Click a file to open it, click a dir to re-root there |
| `cmacs-libregnum-gobject-graph` | Live GType tree (`C-u` asks for a name prefix, e.g. `Lrg`) |
| `cmacs-libregnum-mind-map` | Org heading tree as a radial map |
| `cmacs-libregnum-toggle-animation` (`a`) | Switch between on-demand and continuous rendering at `cmacs-libregnum-target-fps` (60) |
| `cmacs-libregnum-play` / `-game-quit` (`C-c C-q`) | Host a compiled game module `.so` / quit it |
| `g g` / `g r` / `g s` | `-redraw-current` / `-reload-from-buffer` / `-save-to-buffer` |

Primitives: `cmacs-libregnum-set-animated BUFFER FLAG &optional FPS`, `cmacs-libregnum-load-game`, `-unload-game`, `-game-loaded-p`, `cmacs-libregnum-set-starfield BUFFER COUNT RADIUS &optional SEED`, `cmacs-libregnum-set-bloom BUFFER AMOUNT` (0 off to 2; only what is brighter than white spills).

Antialiasing: `cmacs-libregnum-antialias` (4 samples; nil = off; use `setopt`) covers every 3D view; `(cmacs-libregnum-antialiasing BUFFER)` is what a view got.

## lrgeditor (libregnum's full editor inside Emacs)

`M-x cmacs-lrgeditor &optional PATH` opens the buffer `*lrgeditor*`. PATH is a project directory, a `project.ryaml` or a `.rlevel`. Mouse input goes to the editor from C. Keys are forwarded through `cmacs-lrgeditor-mode-map`, so the editor's own shortcuts work (Ctrl+S, F5 play, ...).

- Emacs commands live behind `cmacs-lrgeditor-prefix` (`C-\`): `o` other window, `x` M-x, `a` run an action, `f` open, `n` new project, `s` show the socket, `k` close. `cmacs-lrgeditor-passthrough-keys` (`M-x`, `C-g`) always reach Emacs.
- `C-x C-f` on `.rlevel`, `.rprefab`, `.rmat`, `project.ryaml`, ... opens the file in the shell (`cmacs-lrgeditor-visit-files`). Use `cmacs-lrgeditor-find-file-as-text` to get the text instead.
- Protocol server: `cmacs-lrgeditor-start-server` (t) serves the editor protocol on `cmacs-lrgeditor-socket`, which `lrgeditorctl --socket` uses. Rendering: `cmacs-lrgeditor-fps` (30), going idle after `cmacs-lrgeditor-idle-seconds` unless a job, play or streaming needs frames.
- Unsaved work: Emacs asks once, by name, before killing the buffer, exiting or opening another level (`cmacs-lrgeditor-confirm-unsaved`). A tool call gets an error instead of a prompt: save first (`lrgeditor_save`). `(cmacs-lrgeditor-unsaved BUFFER)` lists the names. The panel editor (`cmacs-libregnum-editor`, `(cmacs-libregnum-editor-unsaved BUFFER)`) follows the same rules.
- Never generates assets: `generate.start` is refused in C. Use `media_submit`, which asks the user. Ray tracing is off unless `cmacs-lrgeditor-ray-tracing`. Disk cache: `cmacs-lrgeditor-asset-cache`, `-asset-cache-directory`, `-asset-cache-size` (MB).
- Lisp: `cmacs-lrgeditor-open`, `-new-project`, `-run-action ID`, `-actions BUFFER`, `-socket BUFFER`.

MCP tools `lrgeditor_*` (the old `lrg_editor_*` names are aliases). They act on `*lrgeditor*` when it is open, otherwise on the Emacs-panel editor (`M-x cmacs-libregnum-editor`). D-Bus mirror: `org.cmacs.Editor1.Lrg`.

| Tool | Args (`*` required) |
|---|---|
| `lrgeditor_open` | `path` (project dir, `project.ryaml`, `.rlevel`) |
| `lrgeditor_object_tree` | none. Returns name/kind/depth/id |
| `lrgeditor_add_primitive` | `primitive*` (0 plane, 1 cube, 2 circle, 3 uv-sphere, 4 ico-sphere, 5 cylinder, 6 cone, 7 torus, 8 grid), `name` |
| `lrgeditor_add_visual` | `kind*` (2 mesh-asset, 3 sprite, 4 tilemap, 5 light, 6 camera, 7 audio), `asset`, `name` |
| `lrgeditor_move` | `id* x* y* z*` (one undoable edit) |
| `lrgeditor_select` / `_delete` | `id*` |
| `lrgeditor_save` | `path*` (`.rlevel`) |
| `lrgeditor_play` / `_stop` | none |
| `lrgeditor_actions` / `_action` | none / `id*` (e.g. `file.save`, `edit.undo`, `view.top`) |
| `lrgeditor_socket` | none |
| `lrgeditor_methods` | none. Protocol methods allowed below, by class |
| `lrgeditor_query` | `method*`, `params` (object). Read-only methods: `node.tree`, `level.serialize`, `mesh.info`, `pixel.info`, ... |
| `lrgeditor_request` | `method*`, `params` (object). Meshes, sculpt, textures, pixel art, nodes, voxels, `render.still`, ... Long work returns a job |
| `lrgeditor_bench` | `method*` (`substance.test`, `.guesses`, `.report`), `params`. Material tests; asynchronous, up to minutes; writes no file |
| `lrgeditor_jobs` / `_job_cancel` | `id` / `id*` |

The families of libregnum 0.55 and 0.56 are on the allowlist: `power.*`, `ground.*`, `vehicle.*`, `firearm.*`, `fight.*`, `fire.*`, `blast.*`, `foot.*`, `life.*`, `hair.*`, `substance.*`. Start with `X.problems` and `X.list` through `lrgeditor_query`; `fire.run` / `blast.run` / `fight.run` return a job. Empty lists of vehicles, firearms or materials mean libregnum's data is missing (`${datadir}/libregnum`, in the tree `src/share/libregnum`).

`lrgeditor_request` refuses what runs code (`script.*`, `play.start`, `run.start`, `export.run`, `action.run`), what loads projects or levels (use `lrgeditor_open`), `generate.start` and `editor.quit`. The allowlist is `cmacs-libregnum-tools-methods`. `lrgeditor_action` has its own, `cmacs-libregnum-tools-actions`: no `run.*`, `script.*`, `debug.*`, `code.*`, opening, importing, pasting, reloading or quitting; play with `lrgeditor_play`. Level edits can be undone with `action_undo`.

Always read `lrgeditor_object_tree` before using an `id`. The ids are valid only for the current document.

```sh
emacsctl tool lrgeditor open --path ~/game/project.ryaml
emacsctl tool lrgeditor add-primitive --primitive 1 --name Crate
emacsctl tool lrgeditor object-tree
emacsctl tool lrgeditor move --id 3 --x 0 --y 1.5 --z 0
emacsctl tool lrgeditor save --path ~/game/levels/one.rlevel
# legacy verbs: emacsctl lrg open|tree|move|save ...
```

## lrgscript (Elisp as a libregnum scripting language)

The `--with-cmacs-lrgscript` backend, `LRG_SCRIPT_LANGUAGE_ELISP` (`cmacs-lrgscript-language`, 5). Hook errors are caught and logged, and the game loop keeps running.

| Function | Use |
|---|---|
| `cmacs-lrgscript-available-p` | Backend registered? |
| `cmacs-lrgscript-eval CODE` / `-call NAME &rest ARGS` / `-get` / `-set` | Go through the real `LrgScripting` vtable (GValue marshalling). Signals `cmacs-lrgscript-error` |
| `cmacs-lrgscript-attach BUFFER NODE-ID PATH` | Attach a `.el` to an editor node |
| `cmacs-lrgscript-define-node-script` | Macro: `:start/:update/:detach` become the `lrg-script-*` hooks |
| `cmacs-lrgscript-play &key buffer startup update fixed-update draw shutdown focus-gained focus-lost title width height fit level quality scripts` | Host a whole game in a buffer named after TITLE. Returns the game id. `:draw` has a WIDTHxHEIGHT canvas scaled to the window (`:fit nil`: the view itself). `:level FILE.rlevel` plays a 3D level under it: assets baked by a child process behind a loading screen, `:startup` when it is in, `:quality` default `low` (`cmacs-lrgscript-level-quality`), its scripts left out unless `:scripts t` |
| `cmacs-lrgscript-game-world ID` / `-game-renderer ID` / `-game-view ID` / `-game-load-level ID FILE` | The level's `LrgWorld3D` / `LrgWorld3DRenderer` (for `gi-method`), `(W H SCALE X Y)`; ID in a hook is `cmacs-lrgscript-game` |
| `cmacs-lrgscript-run-game BUFFER HOOKS ...` / `-stop-game BUFFER` | The primitives under `-play` |
| `cmacs-lrgscript-clear RGBA`, `-draw-rect X Y W H RGBA`, `-draw-circle X Y R RGBA`, `-draw-line X1 Y1 X2 Y2 RGBA`, `-draw-text TEXT X Y SIZE RGBA`, `-text-width TEXT SIZE` | Call these only inside `:draw` |
| `cmacs-lrgscript-key-down-p KEY`, `-key-pressed-p KEY`, `-mouse-down-p`, `-mouse-pressed-p`, `-mouse-position` | KEY is `?a` or `'left`; `pressed` lasts one frame, ask in `:update`. raylib's own input functions see nothing here |

Keep the simulation pure: put state in `:fixed-update`, input in `:update` and rendering in `:draw`. For everything else, `(gi-call "Graylib" "draw_ring" ...)` or `(gi-call "Libregnum" "Type.function" ...)` reaches the whole engine. A hook's error is shown in `*Messages*` once; never hide calls in `ignore-errors`. For a demo, run `M-x cmacs-lrgscript-breakout`.

```elisp
;;; -*- lexical-binding: t; -*-
(require 'cmacs-lrgscript)
(let ((x 40.0))
  (cmacs-lrgscript-play
   :title "box" :width 480 :height 320
   :update (lambda (dt)
             (when (cmacs-lrgscript-key-down-p 'right)
               (setq x (+ x (* 200 dt)))))
   :draw (lambda ()
           (cmacs-lrgscript-clear '(10 10 16 255))
           (cmacs-lrgscript-draw-rect x 200 40 40 '(120 200 255 255)))))
```

## GNU's Eye (`--with-cmacs-gnuseye`)

`M-x cmacs-gnuseye` opens the dashboard: a toggle pane, the entity list, the globe and an inspector. With a prefix argument it opens the globe only. **Every layer starts off.** A layer fetches data only after it is enabled, and opening the globe fetches nothing except the base maps. Globe keys: `l` layers, `s` search, `f` fly-to, `g r` refresh, `W` weather showcase, `R` animate radar, `P` point forecast, `q` quit.

**Imagery:** day map, city lights, clouds, star sky, planets and Saturn's rings from Solar System Scope (CC BY 4.0: keep the credit), fetched in the background when a globe opens, in `~/.cache/cmacs/gnuseye/textures`. Options: `cmacs-gnuseye-texture-size` (2048/4096/8192), `cmacs-gnuseye-base-texture` (own equirectangular day map, e.g. NASA Blue Marble), `cmacs-gnuseye-night-legibility`, `cmacs-gnuseye-city-lights`, `cmacs-gnuseye-cloud-opacity`, `cmacs-gnuseye-atmosphere`, `cmacs-gnuseye-star-brightness`, `cmacs-gnuseye-map-detail`, `cmacs-gnuseye-label-size`, `cmacs-gnuseye-label-font`; `setopt` applies at once, after `setq` run `cmacs-gnuseye-maps-apply`. From Lisp: `(cmacs-gnuseye-set-map BUFFER 'day PATH)`, `(cmacs-gnuseye-set-appearance BUFFER PLIST)`. Maps load asynchronously: poll `(cmacs-gnuseye-maps-pending)` before a snapshot. The globe has no frame clock; marker changes show at the next main-loop frame, and a hidden globe is not drawn.

| Tool | Args | Notes |
|---|---|---|
| `gnuseye_open` | none | Destructive (opens a buffer) |
| `gnuseye_list_layers` | none | Read-only. Run it first to get layer names |
| `gnuseye_toggle_layer` | `name*` | Starts or stops network fetches |
| `gnuseye_fly_to` | `lat* lon*`, `range` (default 14) | Errors with "No globe open" when the globe is not open |
| `gnuseye_refresh` | none | Refetch every enabled layer |
| `gnuseye_query_entities` | `kind`, `west south east north`, `limit` | JSON |
| `gnuseye_brief` / `gnuseye_cii` | none | Entity counts / country-instability ranking |
| `gnuseye_add_geofence` | `name* lat* lon* radius_km*` | Crossings emit podomation events |
| `gnuseye_weather_showcase` | none | Turns on cyclones, radar, clouds, wind, METARs and alerts |
| `gnuseye_forecast` | `lat* lon*` | 7-day Open-Meteo panel |

```json
{"name": "gnuseye_toggle_layer", "arguments": {"name": "quakes"}}
{"name": "gnuseye_fly_to", "arguments": {"lat": 41.9, "lon": -87.6, "range": 10}}
```

```sh
emacsctl tool gnuseye query-entities --kind aircraft --limit 20
emacsctl gnuseye fly-to 51.5 -0.12        # legacy positional verb
```

**Your own layer:** use `cmacs-gnuseye-define-layer NAME :title :group :kind :fetch :interval :default-on :detail :needs-key :advance :cluster`. The `:fetch` function receives a callback CB. Call CB with a list of plists, each with `:id :lat :lon :label :data`. Use `cmacs-gnuseye-fetch-json` / `-fetch-text` for async GETs. Re-evaluating the form redefines the layer, with no rebuild. A file that has a one-time asset to fetch wraps the fetch in `(cmacs-gnuseye-when-open FN)` instead of fetching at load. Geodesy helpers: `cmacs-gnuseye-haversine`, `cmacs-gnuseye-circle-points`, `cmacs-gnuseye-dead-reckon-layer`.

**API keys:** `cmacs-gnuseye-secret` looks in the env var first, then auth-source (through `cmacs-gnuseye-secret-hosts`), then `$XDG_CONFIG_HOME/cmacs/gnuseye/keys.el`. Put them in `~/.authinfo.gpg`, for example `machine firms.modaps.eosdis.nasa.gov password K` or `machine opensky-network.org login U password P`. After editing keys, run `cmacs-gnuseye-secret-forget`. Never print a key or put one in a tool argument.

## Screensavers (`--with-cmacs-screensaver`)

The 17 modules in `deps/screensavers` (blackhole, helios, earth, saturn, aurora, ..., each with a config of its own name) can be shown four ways:
- the gowl wallpaper or the lock-screen background, rendered by the out-of-process `cmacs-screensaver-render` (the lock background follows `cmacs-gowl-lock-changed-functions`, so every lock path shows it, and is never pushed while unlocked);
- in a buffer (`cmacs-screensaver-play`);
- as a libregnum scene background (`cmacs-screensaver-attach-background BUFFER CONFIG W H`, `-background-resize`, `-detach-background`).

| Defcustom | Default | |
|---|---|---|
| `cmacs-screensaver-configs` | alist `NAME . (:module SYM-or-PATH :args (STR...))` | `:module` is a key of `cmacs-screensaver-modules-alist` |
| `cmacs-screensaver-wallpaper-config` / `-lock-config` | nil | nil means the default config, or for lock the static lock screen |
| `cmacs-screensaver-fps` | 30 | `cmacs-screensaver-pause-when-covered` t; `cmacs-screensaver-pause-in-power-saver` t freezes the renderer through `cmacs-gowl-power-hold-functions` |
| `cmacs-screensaver-start-timeout` | 3 | Seconds to wait for the child's load result |

Tools: `screensaver_list_configs`, `screensaver_status` (`:running :pid :fps :paused :gave-up :targets :wallpaper :lock :last-error`), `screensaver_set_wallpaper` (`config`), `screensaver_stop_wallpaper`, `screensaver_pause`, `screensaver_resume`, `screensaver_restart`, `screensaver_set_fps` (`fps*`, 1-240). The legacy verbs are `emacsctl compositor screensaver[-stop|-status|-fps|...]`.

```sh
emacsctl tool screensaver list-configs
emacsctl tool screensaver set-wallpaper --config blackhole-cool
emacsctl tool screensaver status     # check :gave-up / :last-error before retrying
```

If `:gave-up` is t, the child crashed repeatedly. Read `:last-error` and report it. Do not loop on `screensaver_restart`.

## Read more

- `doc_org/cmacs/cmacs-libregnum.org` (scene buffers, game hosting, *lrgeditor shell*)
- `doc_org/cmacs/lrgscript/index.org`, `doc_org/cmacs/lrgscript/reference.org`, `doc_org/cmacs/lrgscript/games.org`
- `doc_org/cmacs/cmacs-gnuseye.org`, `doc_org/cmacs/gnuseye/layers.org`, `doc_org/cmacs/gnuseye/reference.org`, `doc_org/cmacs/gnuseye/extending.org`
- `doc_org/cmacs/cmacs-screensaver.org`
- `doc_org/cmacs/cmacs-capability.org` (`emacsctl tool` flag rules)
- `lisp/cmacs/cmacs-libregnum-tools.el`, `cmacs-gnuseye-tools.el`, `cmacs-screensaver-tools.el` (tool definitions)
