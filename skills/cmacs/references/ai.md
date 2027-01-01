# cmacs-ai: model calls, chats, region commands and research

How to configure and drive `cmacs-ai` (`--with-cmacs-ai`, gate on `IS-CMACS-AI`): an ai-glib coding-agent surface wrapped in Elisp and C DEFUNs, reachable from Elisp, MCP, D-Bus and `src/emacsctl`.

## Rules for agents

- **Under `--gowl`, Emacs's main thread is the compositor.** A tool-enabled `ai_call` runs a multi-turn tool loop (on a worker thread) of up to about 20 turns, and its tools act on the live session. Keep external tool loops short, and prefer `ai_prompt` (no tools) against a live session.
- **Every `ai_*` tool is hidden from in-process chats.** The C layer always denies `^ai_` on the MCP bridge as a recursion guard, and this cannot be configured. Brigade agents use `web_research` / `web_lql`, not `ai_research`.
- **`ai_prompt`, `ai_call` and `generate_image` are declared `:destructive t`**, because they spend money. Do not loop them.
- **Never put secrets in customize values.** Use `:api-key-env`, environment variables or auth-source.
- **Screen context leaves the machine.** `cmacs-ai-view` sends the names and paths of visible buffers with every chat message. To stop it, set `cmacs-ai-view-attach-mode` to `off`; do not work around it.

## Providers

| Symbol | Wire | Setup |
|---|---|---|
| `claude`, `openai`, `gemini`, `grok`, `ollama` | HTTP | `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, `XAI_API_KEY`, `OLLAMA_HOST` |
| `claude-code`, `claude-tmux`, `opencode`, `grok-build`, `antigravity`, `cursor` | CLI | binary on PATH |
| `codex-cli` (alias `codex`) | CLI | `codex login`. It is sandboxed (read-only by default) and never asks for approval |
| `openai-compatible` | HTTP | `OPENAI_COMPATIBLE_BASE_URL` / `_API_KEY`, or named endpoints (below) |
| `acp` | CLI | Agent Client Protocol agents named in `cmacs-ai-acp-agents` |

- **Defaults:** `cmacs-ai-default-provider` (`'claude`), `cmacs-ai-default-model` (nil means the provider's own default), `cmacs-ai-system-prompt`. Second CLI accounts: `cmacs-ai-cli-config-dirs`, e.g. `((codex-cli . "~/.codex-work"))`.
- **Turn suffix (every CLI, applied when a client is built):** `cmacs-ai-cli-turn-suffix` -- nil keeps ai-glib's "always end with a plain text answer" instruction (`AI_CLI_CLIENT_DEFAULT_TURN_SUFFIX`), `""` sends none, a string is sent verbatim (start it with two newlines). Live, from the next turn: `(cmacs-ai-client-set-turn-suffix HANDLE SUFFIX)` (nil restores the default; signals on an HTTP client); `(cmacs-ai-client-turn-suffix HANDLE)` returns the text actually sent (nil for HTTP).
- **Cgroup per CLI:** `cmacs-ai-cli-cgroup` nil (default; needs a delegated cgroup v2) / `auto` (child of Emacs's own cgroup; works under a systemd user session) / a cgroup v2 dir you own. Each client gets `cmacs-ai-PID-N`; cancel (`cmacs-ai-chat-cancel`, `cmacs-ai-harness-cancel`, i.e. `C-c C-k`) then writes `cgroup.kill`, ending jobs that `setsid()` out of the process group; freeing the client kills and removes it. Any failure is one `*Messages*` line and the CLI runs without a cgroup -- never breaks a turn. claude-tmux is skipped. `(cmacs-ai-client-cgroup HANDLE)` / `(cmacs-ai-harness-cgroup H)` return the dir or nil.
- **Kept process:** `cmacs-ai-cli-keep-process` nil (default: claude-code starts for each turn) / t (kept five minutes) / seconds. Faster first word, same behaviour; claude-code only.
- **Error kinds** in a payload: `session-limit`, `rate-limited`, `signed-out`, `quota`, `session-not-found` (the CLI lost the conversation, nothing was sent; the chat lets go of the id).
- **Model names:** `claude-code` accepts `ollama/NAME`, which runs a local model through the claude CLI. `cmacs-ai-read-model-timeout` bounds how long model completion waits.
- **`grok` and `grok-build` are different backends.** `grok-build` and `opencode` carry no cmacs MCP tools.

### Named OpenAI-compatible servers

Each entry becomes a provider symbol everywhere: chat, `cmacs-ai-call`, the harness, `cmacs-ai-textops-provider`, and brigade agents as `vllm/MODEL`.

```elisp
;;; -*- lexical-binding: t; -*-
(setq cmacs-ai-openai-compatible-endpoints
      '((vllm     :base-url "http://localhost:8000/v1"
                  :model "Qwen/Qwen3-32B" :api-key "")          ; "" = no auth header
        (together :base-url "https://api.together.xyz/v1"
                  :model "deepseek-ai/DeepSeek-V3"
                  :api-key-env "TOGETHER_API_KEY")))            ; prefer env over a literal key
```

The keys are `:base-url`, `:model`, `:api-key`, `:api-key-env`, `:image-model` and `:embedding-model`. Never put `/chat/completions` in `:base-url`. `cmacs-ai-config-set-api-key` / `cmacs-ai-config-set-base-url PROVIDER VALUE` reach every client, existing ones too (nil clears); `cmacs-ai-config-base-url PROVIDER` reads the address back, a key never. Named endpoints keep their own.

## Chat buffers (Org)

- **Opening a chat:** `M-x cmacs-ai-chat`, `cmacs-ai-chat-with-provider`, `cmacs-ai-chat-with-provider-in-directory`, `cmacs-ai-chat-here`. A CLI agent's directory decides which `CLAUDE.md` and project it sees.
- **Resuming and saving:** `cmacs-ai-resume-chat` reopens a chat and replays its visible turns into a new session. Chats autosave to `cmacs-ai-chat-dir` (`cmacs-ai-chat-autosave`, `cmacs-ai-chat-save-name-format`).
- **Forking:** `M-x cmacs-ai-chat-fork` (no key; claude-code and opencode only) opens a new chat with this transcript, provider, model and directory, whose first turn resumes a COPY of this chat's CLI session (`--fork-session` / `--fork`); the original is untouched and the fork is archived to a new file. `user-error` on any other provider (claude-tmux and HTTP included), before the first answer, or mid-turn. Lisp: `cmacs-ai-client-supports-fork-p`, `cmacs-ai-client-session-id`, `(cmacs-ai-client-fork-from HANDLE SOURCE)`, `cmacs-ai-client-fork-pending-p` (one-shot flag: a successful turn clears it, a failed one keeps it so the next send retries the fork).
- **One request at a time per chat:** a second send is refused until the first ends or is cancelled (the compose text stays). Cancelling also stops the tool loop.
- **The transcript is sealed** with a `read-only` text property. Do not try to edit history above `* Compose`.

| Key | Command |
|---|---|
| `C-c C-c` | `cmacs-ai-chat-send-compose` |
| `C-c C-k` | `cmacs-ai-chat-cancel-stream` |
| `C-c C-l` | `cmacs-ai-chat-clear-history` |
| `C-c C-s` / `C-c C-o` | `cmacs-ai-chat-save` / `cmacs-ai-chat-resume` |
| `C-c C-a` | `cmacs-ai-view-attach`: put the visible buffers' text into the compose area |
| `C-c C-i` | `cmacs-ai-chat-attach-image` |
| `C-c C-b` | `cmacs-ai-ingest-chat`: file this chat into the second brain |

Compose-line slash commands run through the hook `cmacs-ai-chat-slash-command-functions`:

| Line | Does |
|---|---|
| `/research Q`, `/research! Q` | cited libresearch answer (`!` runs a deep search) |
| `/fetch URL`, `/lql QUERY` | page text, or LQL rows as a table |
| `/ingest [URL\|PATH]`, `/ingest -p resources -c technical/linux URL`, `/ingest-chat` | secondbrain ingest (`cmacs-ai-ingest-slash-command`) |

- **Ingest settings:** `cmacs-ai-ingest-chat-directory`, `cmacs-ai-ingest-chat-summarize`, `cmacs-ai-ingest-chat-tags`.
- **Other chat surfaces:** `cmacs-ai-voice-chat` gives a whisper → model → piper round trip. `cmacs-ai-agent-open` opens a per-project chat that is seeded from `CLAUDE.md`, `AGENTS.md` or a README.

## Screen context (`cmacs-ai-view`)

- **What it is:** a hint plus an inventory of the visible buffers, minus the AI surfaces themselves. It never includes buffer text unless you ask. It is used by the chat system prompt, by libreclaw, and by the MCP tool `current_view` (whose optional `include_content` argument returns the text too).
- **Redaction:** the redact rules are applied through `cmacs-ai-view--redact` and `--withheld-p`.
- **Knobs:** `cmacs-ai-view-attach-mode` (`hint` or `off`), `cmacs-ai-view-max-buffers` (8), `cmacs-ai-view-inline-max-chars` (12000).
- **Functions:** `cmacs-ai-view-report`, `cmacs-ai-view-inventory`, `cmacs-ai-view-buffers`.

## Region commands, in-buffer send, and FIM completion

- **Region commands:** `cmacs-ai-rewrite-region` (one undo step), `cmacs-ai-explain-region`, `cmacs-ai-doc-region`, `cmacs-ai-test-region`, `cmacs-ai-suggest-commit-message`.
- **`cmacs-ai-send`** answers into the current buffer under the instruction at point. Related commands: `cmacs-ai-send-regenerate`, `cmacs-ai-send-cancel`. `C-u` asks for a provider and model. The whole streamed answer is a single undo step.
- **`cmacs-ai-completion-mode`** is buffer-local idle FIM ghost text, accepted with `TAB`; asynchronous, and an answer that comes after you moved or typed is dropped. Settings: `cmacs-ai-completion-provider` (`claude-code`), `cmacs-ai-completion-idle-delay` (0.3 s).

## AI right-click menu and the result window

- **The menu:** right-click → `AI` → groups Mail, Git, Errors, Terminal, Notes, Ask AI, Chat, Brigade and Tools, each shown only where it applies.
- **Keyboard access:** bind `cmacs-ai-menu-command-map` yourself (cmacs claims no prefix): `a` `cmacs-ai-menu-pick` (completion; tty/Evil), `m` `cmacs-ai-menu`, `s` `cmacs-ai-summarize`, `r` `cmacs-ai-rephrase`, `f` `cmacs-ai-proofread`, `F` `cmacs-ai-proofread-in-place` (async, gowl-safe), `p` `cmacs-ai-reply`, `e` `cmacs-ai-explain`, `?` `cmacs-ai-ask`.
- **Named action commands:** `cmacs-ai-chat-with-this`, `cmacs-ai-spawn-agent`, `cmacs-ai-pin-context`.
- **Running any action:** `cmacs-ai-run-action` checks the action's `:applies` before it runs.
- **Extending the menu:** register a new action with `cmacs-ai-register-action`.

Answers stream into a result window (`cmacs-ai-output.el`). Its session stays alive while the window is open (`cmacs-ai-output-followup`):

| Key | Does |
|---|---|
| `C-c C-c` | follow-up in the same session; nothing is re-sent |
| `g` / `C-c C-r` | run the action again on a new session (not a follow-up) |
| `C-c C-p` | promote to a real chat, handing over the live session and system prompt (`cmacs-ai-output-promote-to-chat`) |
| `C-c C-k` / `q` | cancel and close. Closing cancels generation. |
| `w` / `C-c C-w` | copy the answer |

## The harness (agent sessions)

- **What it is:** `M-x cmacs-ai-harness`, `cmacs-ai-harness-with-provider`, `-with-provider-in-directory`. The transcript belongs to ai-glib. It has grouped tool calls, `/commands` and `@path` mentions.
- **Keys:** `C-c C-c` send (steers a running turn), `C-c C-k` cancel or clear (`cmacs-ai-harness-kill`), `C-c C-p` switch provider (carries CLI history), `C-c C-r` reset, `C-c C-f` fork (`cmacs-ai-harness-fork-session`: a second harness on a copy of the CLI session; claude-code/opencode, same refusals as the chat fork), `C-c C-e`/`C-c E` export Org/markdown, `C-c C-u` usage.
- **Settings:** `cmacs-ai-harness-provider`, `cmacs-ai-harness-model`, `cmacs-ai-harness-enable-tools`, `cmacs-ai-harness-cli-tool-allowlist`, `cmacs-ai-harness-turn-suffix` (nil = whatever `cmacs-ai-cli-turn-suffix` gave; a string overrides it for harness sessions).
- **Lisp:** `(cmacs-ai-harness-fork H)` returns a new handle with history, system prompt, dir and settings, but not custom tools, MCP config or `cmacs-ai-harness-set-env` variables (re-wire them, as after a reset); `cmacs-ai-harness-supports-fork-p`, `cmacs-ai-harness-session-id`, `cmacs-ai-harness-fork-pending-p`, `cmacs-ai-harness-set-turn-suffix`, `cmacs-ai-harness-turn-suffix`.

## One-shot calls: `cmacs-ai-call`

`(cmacs-ai-call PROMPT &rest KEYS)` returns a string and signals `cmacs-ai-error` on failure. It accepts these keys:

| Key | Meaning |
|---|---|
| `:provider`, `:model`, `:system`, `:max-tokens` | which model, and how |
| `:tools` | specs from `cmacs-ai-define-tool` |
| `:builtin-tools` | bash, read, write, edit, glob, grep, ls, web_fetch |
| `:mcp-bridge` | give the model cmacs's own MCP tools |
| `:search-provider` | enable a `web_search` backend |
| `:directory` | where the built-in tools run. Always set it for tool calls. |
| `:images` | `(:file PATH)` or `(:data BYTES :mime TYPE)` plists |

`cmacs-ai-prompt-sync` is the C path with no tools. `cmacs-ai-list-models PROVIDER` lists a provider's models.

```elisp
;;; -*- lexical-binding: t; -*-
(when IS-CMACS-AI
  ;; Plain call on a local model.
  (cmacs-ai-call "Summarise in one line: GLib main contexts" :provider 'ollama)
  ;; Agentic call with a custom tool; the callback's return string goes back to the model.
  (cmacs-ai-call
   "How many lines are in README.org?"
   :directory "~/source/projects/cmacs"
   :tools (list (cmacs-ai-define-tool
                 "count_lines" "Count the lines in a file"
                 '(("path" "string" "File path" t))
                 (lambda (_name input _id)
                   (let ((path (alist-get 'path (json-parse-string input :object-type 'alist))))
                     (with-temp-buffer
                       (insert-file-contents (expand-file-name path))
                       (number-to-string (count-lines (point-min) (point-max))))))))))
```

The same call from other surfaces:

| Surface | Form |
|---|---|
| MCP | `ai_prompt`, `ai_call` (`tools` bool, `images`), `ai_list_providers`, `ai_list_models`, `ai_open_chat`, `ai_embed_similarity` |
| D-Bus | `org.cmacs.Editor1.Ai`: `Prompt (ssss)`, `Call (ssssb)`, `ListProviders`, `ListModels`, `OpenChat`, `GenerateImage` |
| emacsctl | `ai prompt` and `ai call` (flags `-p` provider, `-m` model, `-s` system, `-f` file, `-t` tools; prompt read from stdin or a positional argument) |

```json
{"name": "ai_call", "arguments": {"prompt": "List the TODO headings in ./notes.org", "provider": "claude-code", "model": "sonnet", "tools": true}}
```

```bash
src/emacsctl ai prompt -p ollama -m llama3.2 "Explain g_steal_pointer in one sentence"
src/emacsctl tool ai call --prompt 'What is in ./README.org?' --tools
```

## Tools inside chats

- **Executors:** `cmacs-ai-tools-new` gives an executor with the built-ins. `cmacs-ai-tools-register` adds an Elisp tool; `(cmacs-ai-tools-callback EXECUTOR NAME)` returns its function.
- **Confirmation:** `cmacs-ai-tool-confirm` is nil (full trust) by default. Setting it to `'destructive` prompts before bash, write, edit and every tool without the MCP read-only hint; a function `(FN NAME ARGS-JSON)` returns nil to refuse. Chats and harnesses ask; an in-process agent in the background, `cmacs-ai-call` and batch have nobody to ask, so the call is refused. CLI agents' own tools are not covered.
- **Taking tools away:** `cmacs-ai-enabled-tools` lists the built-ins an executor has; one left out is not advertised and cannot run (`multi_edit` goes with `edit`, `ls` with `glob`, a harness's `task` with any).
- **MCP bridge:** `cmacs-ai-mcp-bridge-allowlist` holds PCRE patterns, not Emacs regexps. `cmacs-ai-mcp-bridge-readonly-only` limits the bridge to read-only tools.
- **History cap:** `cmacs-ai-history-limit` (200 messages) caps the quadratic cost of re-sending the session.

## Web search and libresearch

- **Backend:** `cmacs-ai-search-provider` is one of `auto`, `libresearch`, `brave`, `bing`, `duckduckgo` or nil. `auto` prefers a configured libresearch server. Set it from Lisp with `cmacs-ai-set-search-provider EXECUTOR SYMBOL`.
- **Server lookup** goes through `cmacs-ai-libresearch-endpoint`, in this order: `cmacs-ai-libresearch-url`, then an authinfo entry with `login libresearch`, then `LIBRESEARCH_URL`, then `http://127.0.0.1:8087`.
- **Commands:** `cmacs-ai-research` (`C-u` for deep), `cmacs-ai-web-fetch`, `cmacs-ai-lql`, `cmacs-ai-research-search`, `cmacs-ai-research-environment`.
- **Async API:** `(cmacs-ai-research-request KIND ARG CALLBACK &rest OPTS)`. KIND is one of `research`, `fetch`, `lql`, `search`, `environment`. The callback receives `(:ok ...)`, `(:error MSG)` or `(:cancelled)`.
- **Sync API:** `cmacs-ai-research-sync-text` is safe inside RPC because it never calls `sit-for`.
- **MCP:** `ai_research`, `ai_web_fetch`, `ai_lql`.

```elisp
(cmacs-ai-research-request
 'research "What changed in GLib 2.86?"
 (lambda (p) (when (eq (car p) :ok) (message "%s" (plist-get (cdr p) :text))))
 :deep t :pages 8)
```

## Images

- **Generating:** the `cmacs-ai-image-menu` transient, `cmacs-ai-image`, `cmacs-ai-image-from-selected-text`, `cmacs-ai-image-edit`, `cmacs-ai-image-regenerate`, `cmacs-ai-image-variations`, `cmacs-ai-image-list-models`. In an Org buffer the image is attached to the current node and previewed.
- **Image settings:** `cmacs-ai-image-provider` (`'gemini`), `cmacs-ai-image-model`, `cmacs-ai-image-aspect`.
- **Generating from outside:** MCP `generate_image` (`references` is a comma-separated `PATH::ROLE` string; workspace image files only, anything else is refused), or `emacsctl ai generate-image -p gemini -a 16:9 "PROMPT"`. It takes tens of seconds and does not block Emacs.
- **Vision input:** the `:images` argument on `cmacs-ai-call`, `ai_prompt` and `ai_call`. If the model cannot take images the call is refused, never silently stripped (`cmacs-ai-vision-*` defcustoms).
- **Image, video, 3D and music jobs** (ComfyUI, ACE-Step, Higgsfield, Meshy, PixelLab) go through the C spend gate; see [ai-media.md](ai-media.md).

## Read more

- `doc_org/cmacs/cmacs-ai.org`, `doc_org/cmacs/cmacs-ai-harness.org`, `doc_org/cmacs/cmacs-ai-menu.org`, `doc_org/cmacs/cmacs-ai-images.org`
- `doc_org/cmacs/cmacs-ai-0.13.org`, `doc_org/cmacs/cmacs-redact.org`, `doc_org/cmacs/cmacs-secondbrain.org`
- `cmacs/ai/cmacs-ai-client.c` (fork, turn suffix, cgroup), `cmacs/ai/cmacs-ai-harness.c`
