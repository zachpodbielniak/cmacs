# Media: imgedit, vidstudio, transcode, transcribe, video overlay

How to edit images and video headlessly, run batch ffmpeg and speech-to-text queues, and drive GStreamer video buffers. Camera, hand tracking, SpaceMouse and audio capture are in `devices.md`. Speech engines are in `voice-speech.md`.

## Rules

- **imgedit and vidstudio are headless.** A document is an integer *handle*, and every MCP tool takes one. You need no display, so prefer these tools to driving the mode by keys.
- **Bad input is an error.** `cmacs-vidstudio-error` for a file without a video or a frame over 2^27 pixels, `cmacs-imgedit-error` for a canvas over 2^28. File names are expanded against `default-directory`; saves and exports replace a file only when they are complete.
- **Free what you create.** `cmacs-imgedit-free` and `cmacs-vidstudio-free` release a handle. MCP-created handles live until Emacs exits.
- **Export and render write files.** Write to a path the user named, or to the scratch area. Never overwrite the user's source media.
- **Transcode and transcribe start processes**, and transcode may start podman containers. Queue only the files the user asked for. Leave parallelism at the defaults unless asked, because under `--gowl` the machine is also the desktop.
- **Gate on the build.** Use `(fboundp 'cmacs-imgedit-new)`, `IS-CMACS-VIDSTUDIO`, `(cmacs-transcode-supported-p)` or `(cmacs-transcribe-supported-p)`.

## imgedit (`--with-cmacs-imgedit`)

Commands: `M-x cmacs-imgedit` (`C-u` opens a file), `cmacs-imgedit-open-file`, `-from-clipboard`, `-from-screenshot`. The mode is `cmacs-imgedit-mode`: a canvas with a tools palette on one side and a layers panel on the other.

Keys:

| Keys | Action |
|---|---|
| `b l > r c E t F e` | brush / line / arrow / rect / circle / ellipse / text / bucket / pick |
| `x` | Toggle filled shapes |
| `u` / `U` | Undo / redo |
| `s` | Save |
| `y` | Copy the PNG to the clipboard (the annotation hand-off) |
| `D` | `cmacs-imgedit-diagnose` |

Settings: `cmacs-imgedit-default-zoom`, `cmacs-imgedit-text-size`, `cmacs-imgedit-canvas-background`, `cmacs-imgedit-antialias` (nil), `cmacs-imgedit-resize-filter` (`lanczos3`).

Unbound 0.14 commands: `cmacs-imgedit-toggle-antialias`, `-draw-rounded-rect-cmd`, `-gaussian-blur-layer` (`C-u` asks SIGMA), `-noise-layer`, `-resize-image` (the filter option, but nearest for documents 128 px or less on both sides; `C-u` asks).

**Right-click menu.** It is built from a click context:
- `:layer`, `:layer-hit`, `:x`, `:y`, `:selection`, `:source`, `:buffer`, `:handle`.
- Extend it with `cmacs-imgedit-context-menu-functions`. An item is a plist: `:label`, then `:action` (called with the context), `:command` or `:items`, plus `:enable`, `:visible` and `:in SUBMENU-ID`.
- Submenu ids: `tools edit select transform adjust filter draw sprite file ai`.
- The shared machinery is in `lisp/cmacs/cmacs-media-menu.el`. While an item runs, the context is bound to `cmacs-media-menu-context`.
- A provider in a lazily loaded file must not decide `:visible` with `fboundp` on that file's own functions.

Model DEFUNs. Layers are indexed bottom-up from 0, and colours are RGBA 0-255.

| Area | DEFUNs |
|---|---|
| Documents | `cmacs-imgedit-new W H`, `-open PATH`, `-save HANDLE PATH`, `-export-png-bytes`, `-free` |
| Layers | `-add-layer HANDLE &optional NAME`, `-n-layers`, `-set-active-layer` |
| Drawing | `-set-color H R G B A`, `-fill`, `-draw-line`, `-draw-arrow`, `-draw-rect H X Y W H FILLED THICK`, `-draw-circle H CX CY R FILLED THICK`, `-draw-rounded-rect H X Y W H RADIUS &optional FILLED THICK` (always anti-aliased), `-draw-text H X Y TEXT &optional SIZE`, `-flood-fill` |
| Anti-aliasing | `-set-antialias H ON`, `-antialias-p H`: rect/circle/ellipse as SDFs with a 1-px coverage ramp. Off by default, because edge blends add colours outside a pixel-art palette |
| Filters (0.14) | `-gaussian-blur H RADIUS &optional SIGMA` (CPU `LrgBlur`), `-noise H &optional AMP FREQ SEED KIND OCTAVES` (KIND `value`, `simplex`, `fbm`), `-resize H W H &optional FILTER` (nil bilinear; `box`/`mitchell`/`lanczos3` shrink in linear light, enlarging stays bilinear; other non-nil nearest) |
| Undo | `-push-undo` before an edit of the active layer, `-push-document-undo` before resize/crop/rotate/flip/slice or any layer change, then `-undo` / `-redo`. `cmacs-imgedit-undo-memory` (MiB) bounds the steps |
| Clean-up | `cmacs-imgedit-clean-up FILE CALLBACK :kind :grid :colors` (worker thread), `M-x cmacs-imgedit-clean-up-file`, `cmacs-imgedit-check-asset FILE CALLBACK` |

MCP tools. All need `handle*` except `imgedit_new`, `imgedit_open` and `imgedit_clean_up`.

| Tool | Args |
|---|---|
| `imgedit_new` | `width* height*`. Returns a handle |
| `imgedit_open` | `path*`. Returns a handle and the size |
| `imgedit_info` | Read-only |
| `imgedit_set_color` | `r* g* b*`, `a` |
| `imgedit_draw_shape` | `shape*` (line, arrow, rect, circle, ellipse, rounded-rect), `x1* y1*`, `x2 y2 filled thickness antialias radius` |
| `imgedit_draw_text` | `x* y* text*`, `size` |
| `imgedit_adjust` | `kind*` (brightness, contrast, saturation, threshold or posterize with `amount`; invert, ...) |
| `imgedit_filter` | `kind*` (blur, gaussian or pixelate with `radius`; gaussian `sigma`; noise with `noise` value/simplex/fbm, `amplitude`, `frequency`; sharpen, edge, emboss, bloom) |
| `imgedit_transform` | `kind*` (flip-h, flip-v, rotate-cw, rotate-ccw, resize with `width height filter` lanczos3/mitchell/box/bilinear/nearest) |
| `imgedit_add_layer` | `name` |
| `imgedit_set_layer` | `layer`, `blend` (20 modes: normal, multiply, screen, difference, luminosity, ...), `opacity`, `visible` yes/no, `over_clear` yes/no. One undo step |
| `imgedit_clean_up` | `path*` (a file, no handle), `kind` pixel/sprite/tile, `colors`, `grid`, `background`. Fake pixel art to its true resolution; always a new `NAME-clean.png`. No grid found is an error and leaves no file: pass `grid` if known |
| `imgedit_undo` | none |
| `imgedit_save` | `path*`. Flattens; the format follows the extension |

Example: annotate a screenshot with a red arrow.

```json
{"name": "imgedit_open",       "arguments": {"path": "~/Pictures/shot.png"}}
{"name": "imgedit_add_layer",  "arguments": {"handle": 1, "name": "Notes"}}
{"name": "imgedit_set_color",  "arguments": {"handle": 1, "r": 255, "g": 0, "b": 0}}
{"name": "imgedit_draw_shape", "arguments": {"handle": 1, "shape": "arrow", "x1": 40, "y1": 40, "x2": 200, "y2": 120, "thickness": 4}}
{"name": "imgedit_save",       "arguments": {"handle": 1, "path": "/tmp/shot-annotated.png"}}
```

## vidstudio (`--with-cmacs-vidstudio`; `ffmpeg` binary at runtime)

This is a Reel-based editor. Each track is a transition series of clips. Durations and the playhead are in **frames**. Clips have stable integer ids.

- Open with `M-x cmacs-vidstudio`.
- Keys: `i` import, `C` colour clip, `T` title, `r` track, `t` transition, `e` effect, `s` split at the playhead, `p` play, `E` export MP4, `X` export GIF, `C-x C-s` save to `.vstudio` (shape, caption, gradient, rich-text, loop and freeze clips, anchors, and a video clip's fit/rate/loop included).
- Menu hook: `cmacs-vidstudio-context-menu-functions`. Submenu ids: `effects`, `transition-in`, `export`, `audio`, `ai`, ...
- Playback renders a low-resolution proxy (`cmacs-vidstudio-playback-scale` 0.4).

Model DEFUNs:

| Area | DEFUNs |
|---|---|
| Project | `cmacs-vidstudio-new W H FPS`, `-free`, `-add-track` |
| Clips | `-add-solid-clip H TRACK DUR R G B A`, `-add-image-clip`, `-add-video-clip H TRACK PATH DUR &optional IN-SEC OUT-SEC`, `-add-text-clip` |
| Transitions and effects | `-set-transition H CLIP TYPE OVERLAP EASING`, `-add-effect H CLIP TYPE` |
| Editing | `-split-clip` (the tail is a clip of its own; keyframes are divided) |
| Audio | `-add-audio-file` |
| Output | `-export-still H FRAME PATH`, `-set-export-quality H CRF KBPS` / `-export-quality H` → `(CRF . KBPS)`, `-export-video H PATH &optional CODEC` (0 h264, 1 vp9, 2 h265, 3 prores, 4 av1; returns the encoder that ran, signals when ffmpeg has none for CODEC), `-set-export-threads H N` / `-export-threads H` (vp9 only; 0 = CPU count), `-export-gif` |
| Skeleton2D (0.14) | `-add-skeleton2d-clip H TRACK PATH &optional ANIM DUR` (`.rskel2d` rig), `-set-skeleton2d-placement H CLIP X Y &optional SCALE FLIP-X`, `-set-skeleton2d-playback H CLIP &optional ANIM SPEED LOOP`, `-skeleton2d-blink H CLIP SLOT &optional MIN MAX DURATION SEED`, `-skeleton2d-breathe H CLIP SLOT &optional PERIOD AMOUNT`, `-skeleton2d-lip-sync H CLIP SLOT &optional AUDIO-ID PHONEME-FILE START THRESHOLD CROSSFADE` (returns the viseme key count; neither source switches it off), `-add-skeleton2d-shape-key H CLIP SLOT SHAPE TIME WEIGHT`, `-clear-skeleton2d-shape-keys H CLIP`, `-skeleton2d-info H CLIP`, `-skeleton2d-file-info PATH`. Commands `cmacs-vidstudio-add-skeleton2d`, `-skeleton2d-place`, `-skeleton2d-playback`, `-skeleton2d-set-blink`, `-skeleton2d-set-breathe`, `-skeleton2d-lip-sync-cmd`, `-skeleton2d-key-shape`, `-set-export-threads-cmd` |
| Talking head | `M-x cmacs-vidstudio-talking-head`: TTS (`cmacs-piper-synthesize-to-file`) → audio lane → character lip-synced by loudness + blinking. Options `cmacs-vidstudio-skeleton2d-mouth-slot` (`"mouth"`), `-skeleton2d-eye-slot` (`"eyes"`), `-lip-sync-threshold` (0.03), `-talking-head-voice`, `-talking-head-directory`. For full visemes pass a forced aligner's `start,end,phoneme` CSV (or YAML) as PHONEME-FILE |
| Decode state | `-clip-ready-p`: video decodes in the background |

MCP tools. All need `handle*` except `vidstudio_new`.

| Tool | Args |
|---|---|
| `vidstudio_new` | `width* height*`, `fps` |
| `vidstudio_info` | Read-only. Shows `decoding` markers |
| `vidstudio_add_track` | none |
| `vidstudio_add_clip` | `track* kind*` (video\|image with `path`; solid with `r g b`; text with `text`), `duration_frames` |
| `vidstudio_set_transition` | `clip* type*` (0 fade, 1 dissolve, 2 wipe, 3 slide, 4 zoom, 5 iris, 6 flip, 7 push, 8 clock-wipe), `overlap_frames` |
| `vidstudio_add_effect` | `clip* type*` (0 blur, 1 bloom, 2 color-grade, 3 vignette, 4 grain) |
| `vidstudio_add_keyframe` | `clip_id* param*` (0 opacity, 1 x, 2 y, 3 scale, 4 rotation), `frame* value*`, `easing` |
| `vidstudio_add_audio` | `path*`, `from_frame volume` |
| `vidstudio_split` | `clip* at_frame*` |
| `vidstudio_render_frame` | `frame* path*`. Writes a PNG preview you can look at |
| `vidstudio_export` | `path*`, `format` (mp4 or gif), `codec` (h264, h265, vp9, av1, prores), `threads`. Waits for pending decodes; answers `exported (encoder NAME)` |
| `vidstudio_add_skeleton2d_clip` | `track* path*`, `animation duration_frames x y scale blink_slot breathe_slot`. Returns `clip N` |
| `vidstudio_lip_sync` | `clip* slot*`, `audio_id phoneme_file start`. Neither source switches it off |

Example: two colour cards joined by a dissolve, exported as a GIF.

```elisp
;;; -*- lexical-binding: t; -*-
(let* ((p (cmacs-vidstudio-new 640 360 30.0))
       (a (cmacs-vidstudio-add-solid-clip p 0 60 200 30 30 255))
       (b (cmacs-vidstudio-add-solid-clip p 0 60 30 30 200 255)))
  (unwind-protect
      (progn
        (cmacs-vidstudio-set-transition p b 1 15 0)   ; 0.5 s dissolve
        (cmacs-vidstudio-add-effect p a 3)            ; vignette
        (cmacs-vidstudio-export-gif p "/tmp/demo.gif"))
    (cmacs-vidstudio-free p)))
```

## transcode (pure Elisp; ffmpeg in podman, docker or on the host)

Entry points:
- `M-x cmacs-transcode-video` / `-audio` queue the marked Dired files, or prompt for a file or directory.
- `cmacs-transcode` opens an empty queue.

Queue buffer `*cmacs-transcode*` keys: `a`/`A` add file/directory, `RET` start, `p`/`P` toggle parallel / set job count, `c` codec, `Q` quality, `f` format, `H` cycle hwaccel, `o` output dir, `m`/`x` process missing/existing only, `R` recurse, `E` cycle local/remote execution, `K` kill a job, `L` log.

**Backend.** The env var `CMACS_TRANSCODE_CONTAINER_RUNTIME` wins. Otherwise `cmacs-transcode-backend` decides (`auto` tries podman, then docker, then host). The container image is `cmacs-transcode-container-image` (`docker.io/linuxserver/ffmpeg:latest`). Media is bind-mounted at `/input` and `/output`.

Defaults: `cmacs-transcode-video-codec` `"h265"`, `-video-format` `"mkv"`, `-crf` 26, `-hwaccel` `off`, `-audio-format` `"mp3"` (max-quality presets), `-parallel-jobs` 1, `-output-dir` nil (`output/` under the project root), `-recursive` nil, `-execution` `auto` (a TRAMP input runs on its host).

Two inputs never share an output: a second `a.*` becomes `a.mov.mkv`, then `a.mov-2.mkv`, and an output is never a queued input. An interactive start asks before replacing files not made in this session; from Lisp it only logs.

Queue settings are seeded from these customs once per session. Changing a setting in the buffer never changes the custom.

## transcribe (pure Elisp over whisper/sherpa plus transcode's ffmpeg)

**Entry points**
- `M-x cmacs-transcribe` opens the queue.
- `(cmacs-transcribe-file INPUT &rest OPTS)` queues INPUT and starts at once, which makes it the scripting entry.

**Queue keys:** `RET` start, `v` / `V` visit the `.txt` / `.org`, `s` toggle summaries, `S` summary type, `f` cycle srt/vtt/ts, `o` / `O` transcript / summary directory, `w` threads, `c` model, `i` language.

**Outputs:** `<input>.txt` beside the input (`cmacs-transcribe-naming` `append`). Optional `.srt`, `.vtt` and `.ts.txt`. Two inputs never share an output, an interactive start asks before replacing files not made in this session, and a summary never replaces an Org file that lacks this input's `- Source file:` line.

**Summaries:** with `cmacs-transcribe-summarize`, a `.org` with sections Summary, Metadata and Transcript, made asynchronously via cmacs-ai. Templates are `cmacs-transcribe-summary-templates` (general, meeting, lecture, ...).

**Knobs:** `cmacs-transcribe-threads` 4, `-parallel-jobs` 1, `-model` nil, `-language` nil, `-diarize` nil, `-output-dir` nil, `-summary-dir` nil.

**Hooks** (abnormal, one INFO plist each):
- `cmacs-transcribe-after-transcription-functions` runs after the `.txt` is written.
- `cmacs-transcribe-after-summary-functions` runs after the `.org` is written.
- INFO keys include `:input-file`, `:text-file`, `:org-file`, `:text`, `:segments`, `:duration-seconds`, `:file-hash`, `:model`, `:language`, `:tags`.

```elisp
;;; -*- lexical-binding: t; -*-
(add-hook 'cmacs-transcribe-after-summary-functions
          (lambda (info)
            (message "summarised %s -> %s"
                     (plist-get info :input-file) (plist-get info :org-file))))
(cmacs-transcribe-file "~/recordings/standup.m4a"
                       :summarize t :summary-type 'meeting
                       :summary-dir "~/Documents/notes/00_inbox/")
```

The single-file MCP tool is `transcribe` (`audio_path*`, `language backend model diarize`), or `emacsctl tool audio transcribe --audio-path FILE`. It is documented in `voice-speech.md`.

## transcribe-realtime (live transcript of a meeting)

`M-x cmacs-transcribe-realtime` (`C-c v t`) transcribes the default microphone ("Me") and what the default output plays ("Them") into a buffer while it is said. `cmacs-transcribe-realtime-specific` (`C-c v T`) picks the devices for one session, each side can be `none`. `cmacs-transcribe-realtime-recover` finishes one that a crash interrupted.

- **Only the user can start or resume it.** Agents, MCP, D-Bus, `emacsctl eval`, timers and hooks are refused, and there is no tool for it. Tell the user the command instead.
- **Keys:** `C-c C-c` pause/continue, `C-c C-k` stop, `C-c C-s` or `s` summary, `C-c C-S-s` or `S` summary asking for the model, `RET` play from the line, `S-<return>` or `P` open mpv there, `m` bookmark, `a` note, `c` catch me up, `F` follow, `o` open the file, `q` bury (goes on recording).
- **Files:** `~/Documents/recordings/meetings/<date>_<title>/` with `transcript.org`, `audio.ogg`, `summary.org`. Reading those is fine; the live buffer is hidden from `current_view`.
- **Options** (`cmacs-transcribe-realtime-*`): `-inputs`, `-outputs` (`(default)` or device names from `M-x cmacs-transcribe-realtime-devices`, nil = none), `-text-mode` (`corrected`, `sentences`, `streaming`), `-directory`, `-save-audio`, `-audio-bitrate`, `-diarize`, `-labels`, `-output-detection` (`sound`: anything an output plays, `voice`: talking only), `-echo-similarity`, `-catch-up-minutes`, `-play-seconds`, `-mpv-command`, `-summary-type`, `-auto-summarize`, `-timestamps`. Models: speech feature `transcribe-realtime`. Summary model: `cmacs-transcribe-summary-provider` / `-model`, else the cmacs-ai defaults.
- **Hooks:** `cmacs-transcribe-after-transcription-functions` (`:source` is `"cmacs-transcribe-realtime"`) and `cmacs-transcribe-realtime-finished-functions`, which adds `:directory`, `:title`, `:notes`.

```elisp
;;; -*- lexical-binding: t; -*-
(setq cmacs-transcribe-realtime-text-mode 'sentences   ; less CPU
      cmacs-transcribe-realtime-outputs '(default)
      cmacs-transcribe-summary-provider 'ollama)       ; stays on this machine
(cmacs-speech-set 'stt-live 'whisper :feature 'transcribe-realtime
                  :model "ggml-small.en.bin")
```

## Video overlay (`cmacs/video`, GStreamer `playbin3`, pgtk)

- Inline: `#+BEGIN_VIDEO :src URI :width :height :autoplay :loop :start :audio :volume :insecure :ca-file :latency` in Org.
- Standalone: `M-x cmacs-video-open-file` / `-open-url` open the buffer `*cmacs-video: NAME*` in `cmacs-video-mode`. Keys: `t` play/pause, `s` seek, `,`/`.` ±5 s, `m` mute, `p` snapshot, `q` close.
- Lisp: `(cmacs-video-open URI &rest PLIST)`, which also takes `:on-state FN` with signature `(FN HANDLE STATE &optional DETAIL)`. Also `cmacs-video-list`, `cmacs-video-state`, `cmacs-video-snapshot-to-file HANDLE PATH`, `cmacs-video-close`.
- An RTSPS certificate is checked in full: a self-signed camera or NVR needs `:ca-file FILE` (a PEM copy of its certificate, trusted alone; the host name must still match) or `:insecure t`, which checks nothing.
- Defaults: `cmacs-video-default-latency-ms` and `cmacs-video-rtsps-insecure-by-default`.
- MCP: `video_list` (no arguments) and `video_snapshot` (`handle*`), which returns the current frame as a PNG image.

```sh
emacsctl tool video list          # then MCP video_snapshot {"handle": N}
```

## Read more

- `doc_org/cmacs/cmacs-imgedit.org`, `doc_org/cmacs/cmacs-vidstudio.org`
- `doc_org/cmacs/transcode/index.org`, `doc_org/cmacs/transcode/reference.org`
- `doc_org/cmacs/transcribe/index.org`, `doc_org/cmacs/transcribe/reference.org`, `doc_org/cmacs/transcribe/realtime.org`
- `doc_org/cmacs/cmacs-video.org`
- `lisp/cmacs/cmacs-media-menu.el`, `cmacs-imgedit-tools.el`, `cmacs-vidstudio-tools.el`, `cmacs-video-tools.el`
