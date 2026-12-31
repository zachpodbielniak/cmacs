# Voice and speech in cmacs

How to configure, use and drive speech in cmacs: whisper.cpp STT, piper TTS, the sherpa-onnx engine, the `cmacs-speech` layer that picks between them, the shared mic engine, the voice loop and voice commands.

## Mental model

| Layer | File / dir | Role |
|---|---|---|
| `cmacs-speech` | `lisp/cmacs/cmacs-speech*.el` | Chooses an engine and model per *component* and *feature*. Features never name an engine. |
| whisper.cpp | `cmacs/whisper/`, `cmacs-whisper*.el` | Offline STT, Silero VAD, PCM helpers (`--with-cmacs-whisper`, needs `--with-cmacs-audio`) |
| sherpa-onnx | `cmacs/sherpa/`, `cmacs-speech-sherpa.el` | Streaming ASR, wake words, VAD, in-process TTS, diarization, speaker ID, punctuation, lang ID, tagging, denoise, separation (`--with-cmacs-sherpa`, flag `IS-CMACS-SHERPA`) |
| piper | `cmacs/piper/`, `cmacs-piper.el` | TTS as a subprocess (fallback engine) |
| cmacs-voice | `lisp/cmacs/cmacs-voice.el` | The ONLY microphone owner and the TTS queue; every voice feature is a client |
| cmacs-audio | `cmacs/audio/`, `cmacs-audio*.el` | GStreamer capture/playback, `#+BEGIN_AUDIO` blocks, file recorder |

Rule: never open the mic yourself; everything but `cmacs-audio-record-to-file` goes through `cmacs-voice` (test `cmacs-voice-test-engine-is-the-only-mic-owner`).

## Components and features

- Components: `stt`, `stt-live`, `stt-stream`, `wake`, `vad`, `tts`, `diarize`, `speaker-id`, `punctuate`, `lang-id`, `audio-tag`, `denoise`, `separate`.
- Features (consumers): `voice-loop`, `dictate`, `voice-commands`, `ai-voice`, `brigade`, `vr`, `gowl-macro`, `transcribe`, `transcribe-realtime` (raises no speech events), `secondbrain`, `meeting`, `libreclaw`, `audio-org`, `rpc`, `reader`. RPC callers resolve as feature `rpc`.

Precedence, highest first: `cmacs-speech-with-config` around a call > session override (settings buffer `o`, or `speech_set` over RPC) > init.el (`cmacs-speech-config` / `cmacs-speech-set`) > `cmacs-speech-state-file` (`~/.config/cmacs/speech.eld`) > `auto` (`cmacs-speech-auto-preference`). `auto` keeps whisper for STT/VAD until a sherpa model for that component is installed. `M-x cmacs-speech-describe` says which layer answered.

## Configure (init.el)

```elisp
;;; -*- lexical-binding: t; -*-
(with-eval-after-load 'cmacs-speech
  (cmacs-speech-set 'stt 'whisper :model "ggml-large-v3-turbo-q5_0.bin")
  (cmacs-speech-set 'stt-stream 'sherpa
                    :model "sherpa-onnx-streaming-zipformer-en-2023-06-26")
  (cmacs-speech-set 'wake 'sherpa
                    :model "sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01"
                    :phrases '("jarvis" "hey cmacs"))
  (cmacs-speech-set 'tts 'sherpa :model "kokoro-en-v0_19" :speaker 3 :speed 1.1)
  ;; Dictation only (:feature scopes the choice to one consumer).
  (cmacs-speech-set 'stt-live 'sherpa :feature 'dictate
                    :model "sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8"))

(cmacs-speech-with-config '((tts sherpa :model "vits-piper-en_GB-alan-medium"))
  (cmacs-speech-speak "Cheerio"))   ; one call, one voice
```

Options by backend: `:language` (whisper, sherpa), `:threads` (whisper, sherpa; default `cmacs-speech-threads`, 4, which every whisper transcription and sherpa's offline recognizer use when no count is given), `:hotwords` (sherpa), `:phrases` / `:keyword-score` / `:keyword-threshold` (wake), `:speaker` / `:speed` (sherpa tts), `:embedding` / `:num-speakers` / `:threshold` (diarize). `cmacs-speech-unset` forgets an init.el choice.

## Settings buffer: `M-x cmacs-speech` (`C-c v ,`)

| Key | Command | Does |
|---|---|---|
| `RET` | `cmacs-speech-ui-act` | choose engine+model / use or download model |
| `s` / `m` | `cmacs-speech-ui-choose-backend` / `-choose-model` | engine / model (`C-u s` = session only) |
| `o` / `u` | `cmacs-speech-ui-override` / `-unset-at-point` | session override / drop it |
| `d` / `D` / `c` | `cmacs-speech-ui-download` / `-delete` / `-cancel` | download, trash, cancel (resumable `.part`) |
| `a` / `x` | `cmacs-speech-ui-audition` / `-try` | hear a voice / round-trip test without a mic |
| `R` | `cmacs-speech-ui-bench` | rank installed recognizers by WER |
| `p` / `P` | `cmacs-speech-ui-enroll` / `-forget` | enroll / forget a speaker |
| `i` | `cmacs-speech-ui-export` | choices as `cmacs-speech-set` forms |
| `?` | `cmacs-speech-ui-dispatch` | transient of every command |

## Models

- Store: `cmacs-speech-models-directory` (`~/.local/share/cmacs/speech-models/` with `whisper/`, `piper/`, `sherpa/<id>/`), then `cmacs-speech-models-extra-directories`, legacy `whisper-models/` + `piper-voices/`, then `cmacs-speech-system-models-directory` (`/usr/share/cmacs/speech-models/`).
- Downloads are NEVER automatic: `M-x cmacs-speech-models-get`, `M-x cmacs-whisper-download-model` (default `ggml-base.en.bin`), `M-x cmacs-whisper-download-vad-model` (Silero, ~1 MB), or `d` in the buffer. curl `.part` -> sha256 -> extract -> atomic rename. RPC callers cannot start downloads.
- sherpa model dirs are recognised by their files (transducer, whisper, moonshine, CTC, Piper/VITS + `espeak-ng-data/`, Kokoro `voices.bin`, VAD, pyannote, speaker embedding). `cmacs-speech-sherpa-prefer-int8` picks int8 files.

## Elisp API (all async, callbacks on main thread, failures as `((:error . MSG))`)

| Function | Result |
|---|---|
| `cmacs-speech-transcribe` PCM CB `&key` feature component backend model language rate | `((:text . S) (:segments ...) (:backend . B) (:model . M))` |
| `cmacs-speech-transcribe-file` FILE CB `&rest` keys | same, any file ffmpeg reads |
| `cmacs-speech-stream-open` `&key` feature on-partial on-final on-error | stream for `cmacs-speech-stream-feed` / `-finish` / `-close`; nil without a streaming engine |
| `cmacs-speech-wake-open` PHRASES ON-HIT `&key` feature | spotter, or nil |
| `cmacs-speech-synthesize` TEXT CB `&key` voice backend speed speaker stream feature | `((:pcm . S) (:sample-rate . R))`; token for `cmacs-speech-cancel` |
| `cmacs-speech-speak` TEXT `&key` voice speed speaker feature | plays (streamed); `cmacs-speech-stop-speaking` stops |
| `cmacs-speech-synthesize-to-file` TEXT FILE `&optional` CB | WAV file |
| `cmacs-speech-diarize` / `-diarize-file` | `(:segments ((:start :end :speaker)...) :num-speakers)` |
| `cmacs-speech-identify-speaker` / `-enroll-speaker` | matches / persisted enrollment |
| `cmacs-speech-punctuate` TEXT CB | `((:text . PUNCTUATED))` |
| `cmacs-speech-label-speakers` TURNS SEGMENTS | org lines `- *Speaker N* [time] text` |

PCM = unibyte S16LE mono, 16 kHz unless `:rate`. Convert with `cmacs-speech-read-wav`, `cmacs-speech-write-wav`, `cmacs-speech-file-pcm`. Events: `cmacs-speech-event-functions` `(EVENT PLIST)` with `transcription`, `keyword`, `speaker`, `synthesis`; podomation sees `on_transcription_ready`, `on_keyword`, `on_speaker`, `on_voice_command`. New engines: `cmacs-speech-define-backend`.

```elisp
;;; -*- lexical-binding: t; -*-
;; Transcribe a meeting and drop the text in a buffer, without blocking.
(cmacs-speech-transcribe-file
 "~/meeting.m4a"
 (lambda (r)
   (if-let* ((err (alist-get :error r)))
       (message "transcribe failed: %s" err)
     (with-current-buffer (get-buffer-create "*meeting*")
       (erase-buffer) (insert (alist-get :text r))
       (display-buffer (current-buffer)))))
 :feature 'transcribe :component 'stt)
```

## whisper / piper / sherpa primitives (low level)

- whisper: `cmacs-whisper-transcribe-file` / `-pcm` (sync) and `cmacs-whisper-transcribe-async` / `-pcm-async`, all `(MODEL WAV-or-PCM [CALLBACK] &optional LANGUAGE THREADS)`; `cmacs-whisper-model-path`; streaming VAD `cmacs-whisper-vad-open` / `-feed` / `-reset` / `-close` / `-list`; `cmacs-whisper-pcm-levels`, `cmacs-whisper-pcm-resample`. Sync calls block the caller's thread: never from RPC under `--gowl`. ggml's CPU code is a runtime-chosen `libggml-cpu-<level>.so` beside `libggml` (`CMACS_GGML_BACKEND_DIR` overrides); `cmacs-whisper-print-system-info` shows the chosen level, and no usable backend is `((:error . "cmacs-whisper: no ggml CPU backend ..."))`, never a crash.
- piper: `cmacs-piper-speak`, `cmacs-piper-speak-async`, `cmacs-piper-speak-region` (`C-c v s`), `cmacs-piper-speak-buffer`, `cmacs-piper-stop` (`C-c v S`), `cmacs-piper-stop-all`, `cmacs-piper-list-voices`, `cmacs-piper-synthesize-to-file` (a `.onnx` VOICE pins piper). Voices from `cmacs-piper-voices-search-path`; needs `piper` on PATH (`pip install --user piper-tts`) and `espeak-ng`.
- sherpa kinds (`(cmacs-sherpa-kinds)`): `asr`, `stream-asr`/`stream`, `kws`/`kws-stream`, `vad`, `tts`, `diarize`, `speaker`, `punct`, `punct-online`, `lid`, `tag`, `denoise`, `denoise-stream`, `separate`. API: `cmacs-sherpa-open-async` (prefer; `cmacs-sherpa-open` blocks), `cmacs-sherpa-submit`, `cmacs-sherpa-cancel`, `cmacs-sherpa-close`, `cmacs-sherpa-info`, `cmacs-sherpa-loaded`, `cmacs-sherpa-config-keys`, `cmacs-sherpa-kws-tokenize` (debug a wake word that never fires), `cmacs-speech-sherpa-unload-all`. Config keys are sherpa struct paths, generated from `c-api.h`.

## Shared mic engine (`cmacs-voice.el`)

- `cmacs-voice-acquire` ID `:consumer :suspend :resume :preempt :exclusive`; one 16 kHz capture (`cmacs-voice-device`, else `cmacs-audio-default-device`).
- Streaming clients (the loop) yield to exclusive push-to-talk clients; `cmacs-voice-ptt-stops-speech` silences TTS when PTT starts.
- PTT: `cmacs-voice-ptt-start` ID `&key max-seconds on-timeout preempt`, `cmacs-voice-ptt-stop` (returns PCM), `cmacs-voice-ptt-cancel`, `cmacs-voice-ptt-active-p`.
- `cmacs-voice-transcribe` PCM CB (wipes PCM after), `cmacs-voice-speak` TEXT `&optional` VOICE (ordered queue), `cmacs-voice-stop-speaking`, `cmacs-voice-run-later`. State: `cmacs-voice-owner`, `cmacs-voice-mic-open-p`, hook `cmacs-voice-owner-change-functions`.
- Taps, several devices at once: `cmacs-voice-tap-open` `&optional` DEVICE MONITOR (MONITOR = record what output DEVICE plays; nil = default), `cmacs-voice-tap-read` (PCM, `""` when nothing new, nil when failed), `cmacs-voice-tap-close`. A named device is recorded or nothing is.

## Keys under `C-c v` (`cmacs-voice-map`)

| Key | Command |
|---|---|
| `d` | `cmacs-whisper-dictate` (toggle dictation at point; streams with `cmacs-whisper-dictate-streaming`) |
| `s` / `S` | `cmacs-piper-speak-region` / `cmacs-piper-stop` |
| `r` `R` `p` `x` | `cmacs-audio-record-to-file` / `-finish-recording` / `-play-file` / `-stop-all` (also ends dictation and turns the voice loop off) |
| `t` / `T` | `cmacs-transcribe-realtime` / `-specific`: live transcript of mic + speakers (see `media.md`) |
| `l` / `j` | `cmacs-voice-loop-mode` / `cmacs-voice-loop-listen-now` |
| `v` / `?` | `cmacs-voice-command` (PTT command) / `cmacs-voice-commands-help` |
| `,` | `cmacs-speech` settings |

Dictation: spoken `cmacs-whisper-dictate-command-words` ("new line", "period"), `cmacs-whisper-dictate-window-seconds`, `cmacs-whisper-dictate-partial-interval`.
## Voice loop ("Jarvis")

`cmacs-voice-loop-mode` (`C-c v l`): mic stays open, wake phrase + request, partials, reply spoken sentence by sentence, barge-in. Off by default; turning it off closes the mic. Audio is memory-only unless `cmacs-voice-loop-save-directory` is set.

| Variable | Default | Meaning |
|---|---|---|
| `cmacs-voice-loop-wake-phrase` | `"jarvis"` | string or list; nil = open mic (sends everything) |
| `cmacs-voice-loop-routes` | nil | `(PHRASE . TARGET)`: `chat`, `commands`, `(agent NAME)`, function |
| `cmacs-voice-loop-default-route` | `chat` | unrouted phrases / open mic |
| `cmacs-voice-loop-use-keyword-spotter` | t | wake via sherpa KWS when `wake` has one |
| `cmacs-voice-loop-wake-model` | `"ggml-tiny.en.bin"` | whisper wake + partials model |
| `cmacs-voice-loop-tts-gating` | `threshold` | self-echo: `threshold`, `mute`, `none` (headset / AEC) |
| `cmacs-voice-loop-barge-in` | t | talking over a reply interrupts it |
| `cmacs-voice-loop-send-function` | `cmacs-voice-loop-send-to-chat` | where final text goes |

Commands: `cmacs-voice-loop-start` / `-stop`, `cmacs-voice-loop-stop-speaking`, `cmacs-voice-loop-status` (first stop when it never wakes), `cmacs-voice-loop-echo-cancel-config` (PipeWire WebRTC AEC; `C-u` writes it). Hooks: `cmacs-voice-loop-state-change-functions`, `cmacs-voice-loop-partial-functions`, `cmacs-voice-loop-utterance-functions`.

```elisp
;;; -*- lexical-binding: t; -*-
;; Three names: talk, command the desktop, delegate to a brigade agent.
(setq cmacs-voice-loop-wake-phrase '("jarvis" "computer" "friday")
      cmacs-voice-loop-routes '(("computer" . commands)
                                ("friday"   . (agent researcher))))
```

## Voice commands (`cmacs-voice-commands.el`)

Direct actions, no model: workspaces, focus/close windows, layouts, gowl macros, brigade tools ("use tool NAME for ARG"), podomation events, Emacs commands. Registry `cmacs-voice-commands` of `(REGEXP FUNCTION DOC PROPS)` with `:context`, `:when`, `:destructive`; add with `cmacs-voice-define-command`. Destructive actions confirm per `cmacs-voice-confirm-destructive` (`t`, `keyboard`, nil).

```elisp
(cmacs-voice-define-command
 "\\(?:open\\|show\\) \\(?:my \\)?inbox"
 (lambda () (find-file "~/Documents/notes/00_inbox/00_index.org"))
 "open inbox")
```

## Driving from outside (MCP, D-Bus, emacsctl)

| MCP tool | Args | Notes |
|---|---|---|
| `transcribe` | `audio_path`, `language?`, `backend?`, `model?`, `diarize?`, `threads?` | async, 1200 s timeout; with `diarize` the turns are always sherpa's and `backend`/`model`/`language` pick the transcription engine |
| `synthesize_speech` | `text`, `output_path?`, `voice?`, `backend?` | destructive (plays sound); `output_path` writes WAV |
| `speech_components` | - | engine/model/source per component |
| `speech_set` | `component`, `backend`, `model?`, `feature?` | session only, never rewrites saved choices |
| `speech_models` | `component?` | installed + downloadable |
| `speech_diarize`, `speech_tag_audio`, `speech_identify_speaker` | `audio_path` | |
| `speech_transcribe`, `speech_who_spoke` / `speech_say` | `path` / `text` | brigade tools; `speech_say` uses the speakers |
| `list_whisper_models`, `list_voices` | - | model / voice files |
| `record_audio` | `seconds`, `output_path?` | opens the MIC; not on the agents surface; irreversible |

```json
{"name": "transcribe", "arguments": {"audio_path": "/home/me/meeting.m4a", "diarize": true}}
```

```bash
src/emacsctl speech components
src/emacsctl speech transcribe ~/note.wav en
src/emacsctl speech who ~/meeting.m4a
src/emacsctl speech set tts piper          # session only
```

D-Bus: `org.cmacs.Editor1.Speech` — `Transcribe`, `Synthesize`, `Components`, `SetComponent`, `Models`, `WhoSpoke`, `ListWhisperModels`, `ListVoices`.

## Agent rules

- Never record, speak aloud or turn on the voice loop unprompted: mic and speakers are the user's. Ask first for `record_audio`, `speech_say`, `synthesize_speech` without `output_path`.
- Use `speech_set` (session) to change engines; never edit `cmacs-speech-state-file` or init.el for the user.
- Do not trigger model downloads; tell the user the `M-x` command and the model id.
- Under `--gowl` RPC runs on the compositor thread: prefer async tools; never call sync whisper/sherpa (`cmacs-sherpa-open`, `cmacs-whisper-transcribe-file`) through `eval`.
- Missing engine: check `IS-CMACS-SHERPA` / `speech_components`; sherpa needs `onnxruntime-devel` at build, `espeak-ng` at runtime.

## Read more

- doc_org/cmacs/cmacs-speech.org, doc_org/cmacs/cmacs-voice.org
- doc_org/cmacs/cmacs-voice-loop.org, doc_org/cmacs/cmacs-voice-commands.org
- doc_org/cmacs/cmacs-whisper.org, doc_org/cmacs/cmacs-piper.org
- doc_org/cmacs/cmacs-sherpa.org, doc_org/cmacs/cmacs-audio.org
