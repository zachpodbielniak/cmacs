# libresearch client and Tallow in cmacs

Search the web through a libresearch server from cmacs, and edit/run/debug Tallow (`.tlw`) code with zero setup. For the server itself load the `libresearch` skill; for the language load the `tallow` skill.

## libresearch

### Facts

- Pure Elisp (`lisp/cmacs/cmacs-libresearch.el`) over cmacs-ai's transport (`cmacs/ai/cmacs-ai-libresearch.c`); **no submodule**. Requires `--with-cmacs-ai`; refinement (`R`) also needs `--with-cmacs-lql`.
- One resolver for the client **and** every AI surface: `cmacs-ai-libresearch-endpoint`. They can never disagree.

### Server resolution (`cmacs-ai-libresearch-endpoint`)

1. `cmacs-ai-libresearch-url` when set to a string
2. auth-source entry with login `cmacs-ai-libresearch-login` (default `"libresearch"`)
3. `LIBRESEARCH_URL`
4. `http://127.0.0.1:8087`

Token (`cmacs-ai-libresearch-token`): that entry's secret → any auth-source entry for the host → `LIBRESEARCH_TOKEN`. Replace wholesale with `cmacs-ai-libresearch-token-function`.

Configure with one authinfo line — **never put the token in customize or init files**:

```
machine search.example.org port 443 login libresearch password YOUR_API_TOKEN
```

Port 443/`https` → `https://`; other ports → `http://host:PORT`. After editing, `(auth-source-forget-all-cached)`. Diagnose with `M-x cmacs-libresearch-server` (prints server, where found, token or not).

### Commands

| Command | Does |
|---|---|
| `cmacs-libresearch-search` | `*Search: QUERY*` grid; server syntax (`!gh`, `site:`, quotes); prefix asks a category |
| `cmacs-libresearch-query` | LQL run **on the server** (`search`, `research`, ...) into a grid |
| `cmacs-libresearch-research` | Cited research answer in Org (prefix: deep) |
| `cmacs-libresearch-fetch` | Page's readable text in Org (prefix: allow Wayback) |
| `cmacs-libresearch-server` | Which server/token is in use |

Grid (`cmacs-lql-results-mode` derivative): `RET` open (gsurf else browser), `f` fetch text, `r` research over marked pages, `i` ingest marked into the second brain (`cmacs-secondbrain-ingest`), `E` write an Org note to `cmacs-libresearch-inbox-directory` (default PARA `00_inbox/personal`), `l` copy Org links, `R` refine locally, `s` search again, `S` next page.

Local refinement (type only the part after `fetch results |`):

```
filter score > 1.5 and url ~ "github.com" | sort score DESC
```

`.lql` files can target the server: `C-c C-t` in `lql-mode`, or file-local `# -*- cmacs-lql-target: libresearch -*-`.

### Agent and AI surfaces

| Kind | Name | Args / notes |
|---|---|---|
| Brigade tool | `web_research` | `question`, `deep` (opt), `pages` 1–20 (opt); slow (minutes); cite sources |
| Brigade tool | `web_lql` | `query` — server-side LQL |
| Brigade tool | `web_search_show` | `query` — opens a grid **in the user's editor** for them to browse |
| MCP | `ai_research`, `ai_web_fetch`, `ai_lql` | C tools on the same transport |
| Chat slash | `/research`, `/fetch`, `/lql` | in `cmacs-ai` chat buffers |
| web_search | `cmacs-ai-search-provider` `auto` | prefers libresearch when `cmacs-ai-libresearch-configured-p` |

```json
{"name": "web_research", "arguments": {
  "question": "What changed in GLib 2.86's GLibUnix GIR annotations?",
  "pages": 6}}
```

```elisp
;;; -*- lexical-binding: t; -*-
;; Point at a self-hosted server without a token in the init file.
(setq cmacs-ai-libresearch-url "https://search.example.org")
(setq cmacs-libresearch-count 50)
```

Pitfalls: searches hitting localhost = no entry found (check `login libresearch` and `auth-sources`); 401 = no token matched; existing chats keep the old search provider (open a new chat).

## Tallow

### Facts

- `--with-cmacs-tallow` (default set). **Nothing is linked into Emacs**: `src/Makefile.in` target `cmacs-tallow-toolchain` builds `deps/tallow`; every tool is a subprocess, so a panic or crashed adapter cannot take down the editor or a `--gowl` session.
- `cmacs-tallow-program` resolves binaries: `$CMACS_TALLOW_DIR` → `deps/tallow/build/{debug,release}` in `source-directory` → `PATH`.
- `tallow-mode` is upstream's (`deps/tallow/editors/emacs`); `tallow.yaml` marks a project root.
- Needs GLib ≥ 2.80; `libffi` for suet (REPL, time travel); `gdb` for `tallow dap`; `dape` package for debugging (never auto-installed).

### Keys in `tallow-mode`

| Key | Command | Does |
|---|---|---|
| `C-c C-c` | `cmacs-tallow-run` | `tallow run` file/project |
| `C-c C-t` | `cmacs-tallow-test` | `tallow test` |
| `C-c C-u` | `cmacs-tallow-fuzz` | contract fuzzing |
| `C-c C-v` | `cmacs-tallow-check` | `tallow check` |
| `C-c C-e` | `cmacs-tallow-explain` | explain diagnostic code |
| `C-c C-d` | `cmacs-tallow-debug` | dape (`tallow`; prefix → `tallow-suet` time travel) |
| `C-c C-z` | `cmacs-tallow-repl` | REPL |
| `C-c C-r` / `C-M-x` / `C-c C-b` | `cmacs-tallow-send-region` / `-send-defun` / `-send-buffer` | eval in REPL |
| `C-c C-a` | `cmacs-tallow-command-map` | one letter per command (Doom: localleader) |

Prefix map extras: `b` `cmacs-tallow-build`, `s` `cmacs-tallow-run-suet`, `w` `cmacs-tallow-run-watch`, `e` `cmacs-tallow-explain-item`, `k` `cmacs-tallow-caps`, `v` `cmacs-tallow-verify`, `n` `cmacs-tallow-new`.

### Language server

- `eglot-server-programs` maps `tallow-mode` → `cmacs-tallow-server-contact` (`tallow lsp`); upstream's registration is disabled so they cannot race. Toggle with `cmacs-tallow-auto-eglot`.
- `cmacs-tallow-format-on-save` (`tallow fmt` via eglot); `cmacs-tallow-completion-preview` (inline preview unless corfu/company present).
- Per-project dirs, safe as file-local: `cmacs-tallow-include-dirs`, `cmacs-tallow-gir-dirs`. C deps: `cmacs-tallow-c-dependencies` (risky; `.dir-locals.el` value is prompted).

```elisp
;; .dir-locals.el
((tallow-mode . ((cmacs-tallow-include-dirs . ("src" "lib"))
                 (cmacs-tallow-gir-dirs . ("build"))
                 (cmacs-tallow-c-dependencies
                  . (:include ("csrc") :pkg ("glib-2.0"))))))
```

### REPL

- `cmacs-tallow-repl` runs `tallow-suet repl --json` (or `tallow repl --json` with `cmacs-tallow-repl-backend` `"tallow"`) in `*Tallow*`.
- JSON-lines protocol: `{"id":N,"op":"eval","code":"..."}` → `output`… then exactly one of `value`/`error`/`incomplete`/`exit`. Other ops: `complete`, `type`, `items`, `reset`.
- REPL commands: `:type EXPR`, `:items`, `:reset`; `TAB` completes via the REPL.
- A panic or limit ends only that input. Raw JSON in the buffer = `tallow` on `PATH` predates `repl --json`.

### Debugging (dape)

| Config | Backend | Extras |
|---|---|---|
| `tallow` | `tallow dap` over gdb MI | builds `-g` automatically; restart, setVariable, completions |
| `tallow-suet` | bytecode VM | `stepBack`, `reverseContinue`, `record`/`replay` traces |

Override fields dape-style: `tallow-suet :program "src/main.tlw"`.

### Pitfalls

- A Doom-private `tallow.el` loaded later steals the `.tlw` mode and eglot contact — remove it.
- "no `tallow'" = toolchain not built or not on `PATH` in an installed cmacs.

## Read more

- doc_org/cmacs/libresearch.org
- doc_org/cmacs/tallow.org
- doc_org/cmacs/lql.org
- deps/tallow/docs/compiler/suet.org
