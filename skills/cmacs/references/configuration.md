# Configuring cmacs

Where user configuration lives, how cmacs loads it, how to branch on compiled-in features, and the defcustoms worth knowing per subsystem.

## Load order

1. Normal Emacs init: `early-init.el` / `init.el` in `user-emacs-directory`. On the reference setup that is Doom Emacs (`~/.config/emacs` = Doom core, `~/.config/doom` = private config). `lisp/cmacs/` is on `load-path` via `lisp/subdirs.el`; most commands are autoloaded.
2. After init.el, `lisp/startup.el` (CMACS hunk) runs `(cmacs-config-load-all)` when interactive and an init file is used. That loads, from `cmacs-config-directory` (default `$XDG_CONFIG_HOME/cmacs` = `~/.config/cmacs`, falling back to `user-emacs-directory`):
   - `init.bacon` via `bacon-source` (if `cmacs-config-load-bacon`, default `t`)
   - `init.c` via `crispy-run` (if `cmacs-config-load-crispy`, default `t`)
3. Errors in either become a `display-warning`, never an abort. `cmacs-config-bacon-file` / `cmacs-config-crispy-file` record what loaded.

`init.c` is a full C translation unit with `main()`, linked against `libcmacs-api` (DIRECT transport, runs on the main thread). Check BOTH `init.el` and `~/.config/cmacs/init.c` before "fixing" init behaviour.

```c
/* ~/.config/cmacs/init.c */
#include <cmacs-api.h>

int
main(
	int     argc,
	char  **argv
){
	CmacsApi *api;

	api = cmacs_api_new(NULL);
	if (api == NULL)
		return 1;
	cmacs_set(api, "fill-column", "100");
	cmacs_eval(api, "(global-display-line-numbers-mode 1)");
	cmacs_api_free(api);
	return 0;
}
```

## Branching on features

Every subsystem has an always-bound `IS-CMACS-<NAME>` (alias `is-cmacs-<name>`). Use them so the same config works in stock Emacs builds too (`(boundp 'IS-CMACS-AI)` is nil there).

```elisp
;;; -*- lexical-binding: t; -*-
(when (bound-and-true-p IS-CMACS-GOWL)
  (setq cmacs-gowl-default-layout "tile"
        cmacs-gowl-tag-transition 'random))

(when (bound-and-true-p IS-CMACS-AI)
  (setq cmacs-ai-default-provider 'claude
        cmacs-ai-default-model nil            ; provider default
        cmacs-ai-completion-provider 'claude-code))

(when (bound-and-true-p IS-CMACS-PODOMATION)
  (setq cmacs-podomation-auto-start t
        cmacs-podomation-pod-files '("~/.config/cmacs/auto.pod")))
```

`(cmacs-feature-p 'video)` additionally checks runtime availability (GStreamer/GL). `(cmacs-compiled-features)` lists everything compiled in.

## Key defcustoms by subsystem

| Subsystem | Variable | Default / meaning |
|-----------|----------|-------------------|
| config | `cmacs-config-directory` | `~/.config/cmacs` — where `init.bacon`/`init.c` are looked up first |
| config | `cmacs-config-load-bacon`, `cmacs-config-load-crispy` | `t` |
| ai | `cmacs-ai-default-provider` | `'claude`; also openai gemini grok ollama openai-compatible claude-code opencode codex-cli acp ... |
| ai | `cmacs-ai-default-model` | `nil` = provider default |
| ai | `cmacs-ai-openai-compatible-endpoints` | named OpenAI-compatible servers; each name becomes a provider |
| ai | `cmacs-ai-acp-agents` | named Agent Client Protocol agents (each a provider) |
| ai | `cmacs-ai-completion-provider` | `'claude-code` (inline FIM) |
| ai | `cmacs-ai-textops-provider`, `cmacs-ai-harness-provider` | per-surface overrides |
| ai | `cmacs-ai-libresearch-login` | auth-source login naming the libresearch server |
| ai-brigade | `cmacs-brigade-default-model` | `"claude/claude-sonnet-4-6"` — `provider/model` for agents that name none |
| ai-brigade | `cmacs-brigade-auto-approve` | `t` = every `:confirm` tool runs without asking |
| ai-brigade | `cmacs-brigade-memory-enabled` | `nil`; turn on the notes vector index |
| ai-brigade | `cmacs-brigade-memory-roots` | `~/Documents/notes`, org, excludes `.git` and `04_archives` |
| notes | `cmacs-para-roots` | `("~/Documents/notes")` — PARA roots shared by roamgraph/secondbrain/LQL notes |
| secondbrain | `cmacs-secondbrain-ingest-provider` / `-model` | `'claude-code` / `"sonnet"` |
| secondbrain | `cmacs-secondbrain-ingest-drop-directory` | drop folder for auto-ingest |
| roamgraph | `cmacs-roamgraph-directory` | org-roam tree |
| gowl | `cmacs-gowl-default-layout` | `"tile"` |
| gowl | `cmacs-gowl-default-keybindings` | `t` — install dwm-style binds on `cmacs-gowl-mode` |
| gowl | `cmacs-gowl-default-dropdown-terminal` | dropdown terminal program |
| gowl | `cmacs-gowl-tag-transition` | `'random` — one of seventeen tag-switch animations |
| gowl | `cmacs-gowl-stickers-enabled`, `cmacs-gowl-emoji-enabled` | `t` under `--gowl` |
| gowl | `cmacs-gowl-floatdesk-default-floating` | `'saved` — whether unset workspaces are floating desktops |
| podomation | `cmacs-podomation-auto-start`, `-pod-files`, `-module-dirs` | `nil` / `nil` / `nil` |
| libreclaw | `cmacs-libreclaw-auto-start`, `cmacs-libreclaw-default-ai-provider` | `nil` / provider |
| mcp | `cmacs-mcp-workspace-root`, `cmacs-mcp-workspace-confine` | `nil` (auto) / `t` — `project_*` tool sandbox |
| journal | `cmacs-journal-mode` | OFF by default; building it in records nothing |
| journal | `cmacs-journal-filters`, `cmacs-journal-filter-files` | Elisp rules; YAML at `~/.config/cmacs/journal-filters.yaml` (fails closed on a bad file) |
| journal | `cmacs-journal-expose-to-agents` | `nil` — agents get no activity rows |
| redact | `cmacs-redact-surfaces` | `(tool rpc prompt)` |
| speech | `cmacs-whisper-default-model`, `cmacs-whisper-models-directory` | `"ggml-base.en.bin"` |
| speech | `cmacs-piper-default-voice`, `cmacs-piper-voices-directory` | TTS voice |
| lsp | `cmacs-lsp-auto-start` | `t` — eglot auto-starts the in-binary server |
| lql | `cmacs-lql-notes-directories` | override `cmacs-para-roots` for the `notes` source |
| gsurf | `cmacs-gsurf-default-zoom`, `cmacs-gsurf-download-directory` | browser defaults |
| screensaver | `cmacs-screensaver-default-config` | named wallpaper/lock config |

Grep `(defcustom cmacs-<sub>-` in `lisp/cmacs/` for the full list; `M-x customize-group RET cmacs RET` shows them interactively.

## Secrets and keys

- HTTP AI providers read environment variables (`ANTHROPIC_API_KEY`/`CLAUDE_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, `XAI_API_KEY`/`GROK_API_KEY`, `OPENAI_COMPATIBLE_BASE_URL`/`_API_KEY`). CLI providers (`claude-code`, `codex-cli`) use their own login.
- Lisp `setenv` only changes `process-environment`; C code (ai-glib, GStreamer, libsoup) reads `getenv()`. Use `(cmacs-setenv "NAME" value)` to make a key visible to C.
- auth-source (`~/.authinfo.gpg`) is used by libresearch (`login libresearch`), media services (`cmacs-ai-media-auth-hosts`), gnuseye data layers (`cmacs-gnuseye-secret-hosts`), and dbexplorer connections. Never put secrets in a connection alist or a tracked file.
- Sensitive variables (keys, the redaction rule set) are refused to models by every tool that prints a variable (`cmacs-redact-sensitive-variable-p`).

```elisp
;;; -*- lexical-binding: t; -*-
;; Hand an authinfo secret to ai-glib's C side without putting it in a file.
(require 'auth-source)
(let* ((found (car (auth-source-search :host "api.anthropic.com" :max 1)))
       (secret (plist-get found :secret)))
  (when secret
    (cmacs-setenv "ANTHROPIC_API_KEY"
                  (if (functionp secret) (funcall secret) secret))))
```

```text
# ~/.authinfo.gpg
machine search.example.org port 443 login libresearch password YOUR-TOKEN
```

## Evil / Doom

- cmacs "console" buffers (transcribe/transcode queues, imgedit, vidstudio, calculator, gsurf, gnuseye, players) use bare single-letter keys. Under Evil those would be eaten (evil-snipe owns `s`/`S`/`f`/`t`).
- `lisp/cmacs/cmacs-evil.el` fixes it: `cmacs-evil-setup-mode-map` copies a mode map's own bindings into an Evil *intercept* map for `cmacs-evil-intercept-states` (`normal`, `motion`) and adds the mode to `evil-snipe-disabled-modes`. `cmacs-evil-intercept-mode-map` promotes without copying.
- The Doom leader (`SPC`) still wins via general.el; a mode binding `SPC` keeps it only in vanilla Emacs.
- Your own `evil-define-key` on the same map, run after the mode loads, still overrides:

```elisp
(with-eval-after-load 'cmacs-transcribe
  (evil-define-key 'normal cmacs-transcribe-mode-map "s" #'my-command))
```

- Both entry points are no-ops without Evil.

## Read more

- `doc_org/cmacs/evil.org`
- `doc_org/cmacs/crispy.org`
- `doc_org/cmacs/bacon.org`
- `doc_org/cmacs/cmacs-ai.org`
- `doc_org/cmacs/cmacs-journal.org`
- `doc_org/cmacs/cmacs-redact.org`
- `doc_org/cmacs/podomation.org`
- `doc_org/cmacs/cmacs-para.org`
