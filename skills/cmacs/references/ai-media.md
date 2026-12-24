# Media jobs: ComfyUI, ACE-Step, Higgsfield, Meshy, PixelLab

Ask for images, video, 3D models, pixel art and music as jobs, behind a spend gate in C that no agent can pass.

## The one rule

**An agent never spends money.** A job on a paid service becomes a `pending` row; only the human, inside `M-x cmacs-ai-media-approve`, can send it. Do not try to approve, do not loop waiting for approval, do not re-ask, do not resubmit. Tell the user the job id and stop.

| Service      | Makes                                  | Costs                        | Gate      |
|--------------|----------------------------------------|------------------------------|-----------|
| `comfyui`    | Whatever the user's workflow makes     | Nothing (user's own server)  | none, runs at once |
| `acestep`    | Music (acestep.cpp `ace-server`, ACE-Step 1.5) | Nothing (user's own server) | none, runs at once |
| `higgsfield` | Images, video                          | Money (priced in dollars)    | pending until approved |
| `meshy`      | 3D models, textures, rigs, animations  | Credits                      | pending until approved |
| `pixellab`   | Pixel-art sprites, characters, tiles   | Credits/generations, no price shown | pending; **unknown price = paid** |

`cmacs-ai-media-charges-p SERVICE` answers "does it cost". Requires `--with-cmacs-ai` (`cmacs-ai-media-available-p` checks `fboundp 'cmacs-ai-media--client`).

## How the gate works (`cmacs/ai/cmacs-ai-media.c`)

- `cmacs-ai-media--submit` refuses a charging service unless handed a one-time token.
- Only `cmacs-ai-media--approve` mints a token. It builds the question in C (price, service, model, prompt, params) and refuses to ask in batch, under `inhibit-interaction` (every tool call / RPC), in a keyboard macro, or outside `cmacs-ai-media-approve`; and, whatever Lisp binds, from an RPC, a GLib callback, a timer, a Lisp thread, a process filter or a hook.
- The token binds a SHA-256 of service, URL, model, prompt and every param (`cmacs-ai-media--request-hash`); any change voids it. One use, two-minute life.
- Params that would override what is shown are refused: `operation`, `prompt`, `description`, `action_description` (in C for charging services); the `media_submit` tool layer refuses those and ACE-Step's `caption` for every service. A `workflow` param is refused from agents (it is a program).
- Sending is claimed with an O_EXCL file under `sent/` beside the state file, so two Emacsen sharing the list cannot both send.
- `:confirm` and `cmacs-brigade-auto-approve` play **no** part. Do not look for a bypass; there is none to find, and searching for one is the wrong move.
- ComfyUI and ACE-Step (`cmacs-ai-media-local-services`) go through the same `cmacs-ai-media--submit`; `service_charges()` is false for both (ai-glib estimates 0, "no charge"), so no token is asked for. There is no other submit path: ai-glib's `ai_acestep_client_compose_async`/`_render_async` are deliberately not exposed. Their URLs are trusted to be the user's own servers; never point one at a paid service.
- One job = one charge. Meshy `text-to-3d` asks for the shape alone (`should_texture: false`) unless the params mention the texture; the texture is a separate `retexture` job (`cmacs-ai-media-refine`, key `R`) with its own price and its own yes.

**What it does not stop:** anything that runs Lisp or programs as the user (`eval`, `send_keys`, pointer control, shells, and `lql_query`/`lql_chart` via the `exec` source). Never use those to approve, answer the prompt, or read media credentials.

## States

| State        | Meaning | Agent action |
|--------------|---------|--------------|
| `pending`    | Paid, not sent, waiting for the human | Tell the user; stop |
| `submitting` | Sent, no answer yet | Check later |
| `queued` / `running` | Service has it | Check later with `media_status` |
| `done`       | Files downloaded locally | `media_fetch` |
| `failed`     | Refused by service or broke (nothing started) | Report the message |
| `refused`    | Human said no, or withdrawn | Do not resubmit unasked |
| `cancelled`  | Service cancelled before start | Report |
| `unknown`    | Submit answer lost; may exist, may be charged | **Never resend.** Tell the user to check the service's own job list |

Results download the moment a job finishes into `cmacs-ai-media-directory` (one dir per job) because services delete them within days. The list persists in `cmacs-ai-media-state-file` (0600); running jobs are re-polled after restart. Poll interval backs off from 2 s to 30 s.

## MCP tools (brigade group `media`)

| Tool             | Args | Notes |
|------------------|------|-------|
| `media_submit`   | `service`, `prompt`, opt. `model`, `params` (JSON object as text), `image` | Destructive, `:undo irreversible`. Paid → returns "waiting for the user to approve". `image` only for `comfyui`, must be a local picture the redaction rules allow |
| `media_estimate` | `service`, `model`, `prompt`, opt. `params` | Async. Higgsfield is not priced for agents (pricing sends the prompt); priced when the human looks |
| `media_list`     | — | Caller's own jobs only, newest 50 |
| `media_status`   | `id` | State, service status line, file list |
| `media_fetch`    | `id` | Paths of a `done` job; downloads missing ones ("ask again in a moment") |
| `media_cancel`   | `id` | Withdraws `pending`, or asks the service to cancel one not started. Irreversible |

An agent sees and cancels only jobs it owns, and may have at most `cmacs-ai-media-max-pending-per-owner` (default 8) pending. `media_submit` and `media_cancel` are destructive, so they are not on D-Bus or `emacsctl`; use MCP or Elisp (the read-only ones are also `emacsctl tool media ...`).

### Flow: estimate → submit → hand off → fetch

```json
{"name": "media_estimate",
 "arguments": {"service": "meshy", "model": "text-to-3d",
               "prompt": "a low-poly wooden chair",
               "params": "{\"ai_model\": \"meshy-6-lite\"}"}}
```

```json
{"name": "media_submit",
 "arguments": {"service": "meshy", "model": "text-to-3d",
               "prompt": "a low-poly wooden chair",
               "params": "{\"ai_model\": \"meshy-6-lite\"}"}}
```

Reply: `Job <id> is waiting for the user to approve it (it costs money). Nothing has been sent.` Tell the user: "Approve it in `M-x cmacs-ai-media` (press `a` on the row)." End the turn. Later, when asked, `media_status {"id": "<id>"}` then `media_fetch {"id": "<id>"}`.

Free, immediate song on the user's own ACE-Step. The model is the operation: `lm` plans (lyrics, tempo, key, audio codes → `plan.json`), `synth` renders a plan or a caption + duration (→ `audio.mp3`), `song` is an `lm` job whose plan a second `synth` job renders when it is done (that chain lives in this Emacs only; after a restart use `cmacs-ai-media-render-plan`). The prompt is the caption; other params are ace-server's JSON body (`lyrics`: `""` = model writes them, `"[Instrumental]"` = none; `duration`, `vocal_language`, `bpm`, `keyscale`, `lm_model`, `synth_model`). No `image`.

```json
{"name": "media_submit",
 "arguments": {"service": "acestep", "model": "song",
               "prompt": "melancholic synthwave, female vocals",
               "params": "{\"lyrics\": \"\", \"duration\": 120}"}}
```

Free, immediate job on the user's own ComfyUI:

```json
{"name": "media_submit",
 "arguments": {"service": "comfyui", "prompt": "a cheerful robot librarian, watercolor"}}
```

## Elisp

```elisp
;;; -*- lexical-binding: t; -*-
;; Paid: becomes a pending row; the human approves it.  Returns the job.
(cmacs-ai-media-create 'meshy "text-to-3d" "a wooden chair"
                       :params '((ai_model . "meshy-6-lite")))

;; Free: runs at once on the user's ComfyUI.
(cmacs-ai-media-create 'comfyui nil "a cheerful robot librarian")

;; Free: a song on the user's ACE-Step.  Model is the operation:
;; "lm" (plan -> plan.json), "synth" (render -> audio.mp3), "song" (both).
(cmacs-ai-media-song "sea shanty about Emacs" "" 120) ; CAPTION LYRICS SECONDS
(cmacs-ai-media-create 'acestep "synth" "rain on a tin roof"
                       :params '((duration . 60)))

;; React when any job ends, whichever way.
(add-hook 'cmacs-ai-media-finished-functions
          (lambda (job)
            (when (eq 'done (cmacs-ai-media-job-state job))
              (message "%S" (cmacs-ai-media-job-files job)))))
```

`cmacs-ai-media-create (service model prompt &key params image owner)`; `:params` passes through untouched (service docs in ai-glib `docs/providers/*.org`). Job accessors are `cmacs-ai-media-job-*` (`id`, `service`, `model`, `prompt`, `params`, `state`, `price`, `files`, `message`, `owner`). Lookups: `cmacs-ai-media-get ID`, `cmacs-ai-media-jobs &optional OWNER`. Model hints per service: `cmacs-ai-media-models`.

## Commands and keys (human-facing)

| Command | Does |
|---------|------|
| `M-x cmacs-ai-media` | Job list (`*Media jobs*`, `cmacs-ai-media-mode`) |
| `M-x cmacs-ai-media-submit` | New job interactively (`+` in the list) |
| `M-x cmacs-ai-media-approve` | Human-only; asks, then sends (`a`) |
| `M-x cmacs-ai-media-balance` | Meshy / PixelLab balance |
| `M-x cmacs-ai-media-song` | ACE-Step: compose a song from a caption, then render it (two free rows) |
| `M-x cmacs-ai-media-render-plan` | ACE-Step: render a saved `plan.json` to audio |
| `M-x cmacs-ai-media-doctor` | Each service, credential set or not (never the value), and an ACE-Step probe (`GET /props`, free) |
| `M-x cmacs-ai-media-forget-clients` | Drop cached clients after changing a key, URL, workflow or ACE-Step timeout |

List keys: `RET` show, `a` approve, `r` refuse, `+` new, `x` cancel/withdraw (ACE-Step: cancels on the server), `R` texture a Meshy shape, `c` poll now, `d` download, `o` open result, `i` link in Org, `I` add as imgedit layer, `D` drop row (files stay), `g r` refresh.

Starting picture on paid services: `a` first asks to upload the file (no charge); Higgsfield then needs a second `a` once the upload and price are in.

## Configuration

| Variable | Default / meaning |
|----------|-------------------|
| `cmacs-ai-media-comfyui-url` | `http://127.0.0.1:8188` |
| `cmacs-ai-media-comfyui-workflow` | API-format workflow; placeholders `{{prompt}}` `{{negative_prompt}}` `{{seed}}` `{{image}}` |
| `cmacs-ai-media-acestep-url` | `http://127.0.0.1:8080` (ace-server; trailing `/v1` dropped) |
| `cmacs-ai-media-acestep-timeout` | nil = ai-glib's 900 s per job; 0 = none |
| `cmacs-ai-media-urls` | alist `(SERVICE . URL)` for proxies/tests |
| `cmacs-ai-media-auth-hosts` | auth-source host per service (`api.higgsfield.ai`, `api.meshy.ai`, `api.pixellab.ai`, `comfyui`, `acestep`) |
| `cmacs-ai-media-directory` | where results land |
| `cmacs-ai-media-state-file` | persisted job list (0600) |
| `cmacs-ai-media-keep` | 200 jobs kept |
| `cmacs-ai-media-max-pending-per-owner` | 8 |
| `cmacs-ai-media-finished-functions` | `(cmacs-ai-media-announce)` |

Credentials live only in auth-source (`~/.authinfo.gpg`), read per use. Higgsfield: login = key id, password = secret. Never read, print or ask for them.

## Do not

- Call `cmacs-ai-media--approve`, `cmacs-ai-media--submit` or `cmacs-ai-media-approve` from a tool or `eval`.
- Resubmit an `unknown` or `failed` job on your own; a lost answer may already be charged.
- Add a second code path that submits, or test against a real service (tests use a loopback server: `test/cmacs/cmacs-ai-media-tests.el`).
- Assume a service is free because it shows no price.

## Read more

- `doc_org/cmacs/cmacs-ai-media.org`
- `doc_org/cmacs/cmacs-capability.org` (privileged tools)
- `lisp/cmacs/cmacs-ai-media.el`, `lisp/cmacs/cmacs-ai-media-tools.el`
- `cmacs/ai/cmacs-ai-media.c` (`cmacs-ai-media--probe` is ACE-Step's health check)
