# Devices: camera, hand tracking, SpaceMouse, audio capture

Configure and use cmacs's physical-input and capture subsystems without breaking the privacy invariants. Media editing is in `media.md`. STT/TTS engines are in `voice-speech.md`. VR hands are in `lrgterm-vr.md`.

## Hard rules

- **Never open the camera on your own initiative.** Only `cmacs-camera-start` opens it, or a feature the user started that acquires it (`cmacs-handtrack-mode`). No MCP tool opens the camera, and none should be made to. An agent may read `cmacs-camera-status` / `cmacs-camera-devices`, because listing opens no device.
- **Frames never touch disk.** The preview is a PPM *string* (`cmacs-camera-frame-ppm`). Do not write frames to files.
- **Close means closed.** `cmacs-camera-stop` sets the pipeline to NULL and releases the device (the light goes off) before it returns.
- **Models are downloaded only by the user.** Only the user runs `M-x cmacs-handtrack-download-models`. No other code path fetches the models.
- **The microphone is a privacy boundary too.** Call `record_audio` only when the user asked for a recording.
- **Live sessions:** under `--gowl`, `cmacs-handtrack-pointer-mode` moves the real desktop pointer. Never enable it for the user.

## Camera (`--with-cmacs-camera`, GStreamer)

**Commands:** `M-x cmacs-camera-start` opens the camera; `C-u` picks a device from `cmacs-camera-devices`. `cmacs-camera-stop` closes it. `cmacs-camera-preview` shows a live preview buffer. `cmacs-camera-describe` reports what is open.

**While open:** the mode line shows `cmacs-camera-indicator`, and under gowl a bar toast says "Camera on".

**`cmacs-camera-device` values**

| Value | Source |
|---|---|
| nil | First device (PipeWire before V4L2). The portal inside a Flatpak |
| `"pipewire:SERIAL"` | PipeWire node |
| `"/dev/videoN"` | V4L2 device |
| `"portal"` | Camera portal |
| `"test"`, `"test:ball"` | `videotestsrc`. Use this in tests |
| other string | Device whose name contains it |

**Capture size:** `cmacs-camera-width`, `-height`, `-fps` (640x480 at 30).

**Primitives**

| Function | Purpose |
|---|---|
| `cmacs-camera-open &optional SPEC W H FPS` / `cmacs-camera-close` | Open / close without the indicator |
| `cmacs-camera-acquire` / `-release` | Reference-counted use by features |
| `cmacs-camera-status` | Plist: `:open :pending :source :frames :width :height :error :sandboxed` |

`:pending` means the portal is still waiting for the user to answer the permission dialog. Never use the real device in tests.

```elisp
;;; -*- lexical-binding: t; -*-
;; Test-only pattern (ERT / a child Emacs, never the live session):
;; the synthetic videotestsrc device, always closed again.
(cmacs-camera-start "test")
(unwind-protect (plist-get (cmacs-camera-status) :frames)
  (cmacs-camera-stop))
```

## Hand tracking (`--with-cmacs-handtrack`; onnxruntime optional)

It runs MediaPipe palm and landmark models on an inference thread, fed with the latest camera frame only. Without onnxruntime it still builds, but inference reports itself unavailable.

**Setup**
1. The user runs `M-x cmacs-handtrack-download-models`. The files go to `cmacs-handtrack-models-directory` and are found along `cmacs-handtrack-models-search-path`. Model names are `cmacs-handtrack-palm-model` and `cmacs-handtrack-landmark-model`.
2. Turn on `cmacs-handtrack-mode`. It acquires the camera; turning the mode off releases it.
3. Use `cmacs-handtrack-describe`, `cmacs-handtrack-hands` and `cmacs-handtrack-status` (`:inference :running :frames :results :events :hands :latency-ms :target`) to check it.

**Gestures**

The classifier is `cmacs/gesture/cmacs-hand-gesture.c`, shared with VR. Continuous motion moves the libregnum view in C. Lisp sees only discrete events.

| Gesture | Effect |
|---|---|
| Quick pinch | `<hand-left-pinch>` / `<hand-right-pinch>` |
| Pinch and move | Orbit the scene (`cmacs-handtrack-orbit-gain`) |
| Two hands stretch | Zoom; `<hand-zoom-in>` / `<hand-zoom-out>` at the end |
| Palm up 0.3 s / back down | `<hand-left-palm-up>`, `<hand-right-palm-down>`, ... |

- The target is the libregnum view in the selected window (roamgraph, secondbrain, gnuseye), or `cmacs-handtrack-target`.
- `cmacs-handtrack-pointer-mode` (off by default) makes `cmacs-handtrack-pointer-hand` drive the gowl pointer. A thumb-index pinch is a click or drag. Adding the middle finger turns it into scroll or right-click.
- Test helpers: `cmacs-handtrack--simulate`, `cmacs-handtrack--simulate-pointer`, `cmacs-handtrack--synthetic-landmarks`.

```elisp
;;; -*- lexical-binding: t; -*-
(with-eval-after-load 'cmacs-handtrack
  (keymap-set cmacs-handtrack-mode-map "<hand-right-pinch>" #'other-window)
  (keymap-set cmacs-handtrack-mode-map "<hand-left-palm-up>"
              #'execute-extended-command))
```

## SpaceMouse (`--with-cmacs-spacemouse`, via spacenavd)

**Setup:** spacenavd owns the device. The Fedora packages are `spacenavd`, plus `libspnav-devel` (optional, build only). On an immutable host, layer them into the image and enable the daemon with `systemctl enable --now spacenavd`. Without the daemon, `cmacs-spacemouse-mode` stays silent and retries every 3 s.

**What moves:** motion never reaches Lisp. It is applied in C to `cmacs-spacemouse-target` (or `cmacs-spacemouse-set-target`):

| Target | Moves |
|---|---|
| `auto` | The VR viewer if a headset runs, else the libregnum scene in the selected window, else the 3D lrg frame camera |
| a buffer | That buffer's scene (`M-x cmacs-spacemouse-target-this-buffer`; `-target-auto` to go back) |
| `none` | Nothing; the buttons still work |

**Tuning**

| Custom | Default | Purpose |
|---|---|---|
| `cmacs-spacemouse-sensitivity` | 1.0 | Overall speed |
| `-translation-scale` / `-rotation-scale` | 1.0 | Pan and zoom / orbit speed |
| `-deadzone` | 0.06 | Fraction of deflection ignored at rest |
| `-full-scale` | 350 | Raw value that counts as full deflection; 512 on some older models |
| `-invert` | nil | List of `tx ty tz rx ry rz` to invert, for a cap that moves the wrong way |
| `-dominant-axis` | nil | Only the strongest axis acts |
| `-send-releases` | nil | Also send release events |
| `-socket` | nil | spacenavd's socket; nil for the default |

**Buttons** are the events `<spacemouse-N>`. Bind them in `cmacs-spacemouse-mode-map`; `<spacemouse-1>` is `cmacs-spacemouse-reset-view`.

**Lisp:** `cmacs-spacemouse-start &optional SOCKET NO-RETRY`, `-stop`, `-status` (`:enabled :connected :backend :socket :attempts :motion-events :button-events :target :last-target`), `-describe`. To test without a device, use `cmacs-spacemouse--inject`.

```elisp
;;; -*- lexical-binding: t; -*-
(setq cmacs-spacemouse-invert '(rz) cmacs-spacemouse-deadzone 0.1)
(cmacs-spacemouse-mode 1)
(keymap-set cmacs-spacemouse-mode-map "<spacemouse-2>" #'other-window)
```

## Audio capture and playback (`cmacs/audio`, GStreamer)

**Lisp**

| Function | Purpose |
|---|---|
| `cmacs-audio-record-to-file PATH &optional SECONDS` | Record to a file (`C-c v r`) |
| `cmacs-audio-finish-recording` | Stop recording (`C-c v R`) |
| `cmacs-audio-play-file` | Play a file (`C-c v p`) |
| `cmacs-audio-stop-all` | Stop everything (`C-c v x`) |
| `cmacs-audio-list` | List handles |
| `cmacs-audio-capturing-p HANDLE` | t if HANDLE is a capture stream that is recording |
| `cmacs-audio-level` | `(PEAK . RMS)` dB |
| `cmacs-audio-waveform-svg` | Waveform as an SVG string |

**Org block:** `#+BEGIN_AUDIO :src "x.wav" :width :height :colour`. Start capture with `M-x cmacs-audio-org-record` inside a `:record t` block, and stop with `cmacs-audio-org-finish`. The WAV goes to `cmacs-audio-output-dir`. Recordings are kept whole; if writing fails the mic is released and `cmacs-audio-finish-recording` can save it again.

**MCP:** `record_audio` (`seconds*`, `output_path`) writes a WAV and returns its path. From the shell: `emacsctl tool audio record --seconds 5`.

```json
{"name": "record_audio", "arguments": {"seconds": 5, "output_path": "/tmp/note.wav"}}
```

## Read more

- `doc_org/cmacs/cmacs-camera.org` (camera and hand tracking)
- `doc_org/cmacs/cmacs-spacemouse.org`
- `doc_org/cmacs/cmacs-audio.org`
- `doc_org/cmacs/cmacs-lrgterm.org` (*Hand tracking*, *SpaceMouse in VR*)
- `lisp/cmacs/cmacs-camera.el`, `cmacs-handtrack.el`, `cmacs-spacemouse.el`, `cmacs-audio.el`, `cmacs-audio-tools.el`
