# crispy, bacon and libcmacs-api

Running C (crispy) and shell (bacon) inside cmacs, and the shared C library (libcmacs-api) that lets C code and the shell drive the editor.

## crispy: C as a scripting language (`cmacs/crispy/`, `deps/crispy`)

crispy compiles C with gcc, caches the result as a `.so`, and runs it in-process. `<cmacs-api.h>` and `-lcmacs-api` are available automatically, so a script can drive the editor through the DIRECT transport (synchronous, on the Emacs main thread).

| DEFUN | Returns |
|-------|---------|
| `(crispy-eval CODE)` | exit code of a complete program in CODE |
| `(crispy-eval-string CODE)` | captured stdout |
| `(crispy-run FILE &rest ARGS)` | exit code; used to load `~/.config/cmacs/init.c` |
| `(crispy-compile FILE)` | cached `.so` path, not executed |
| `(crispy-repl-eval CODE)` | exit code; persistent REPL (includes, defines, functions, types accumulate in a preamble) |
| `(crispy-repl-eval-string CODE)` | combined stdout+stderr; bare expressions auto-print `=> VALUE`; compile errors signal `crispy-error` |
| `(crispy-repl-preamble)`, `(crispy-repl-reset)`, `(crispy-cache-status)` | inspect / reset REPL, cache info |

Interactive: `M-x crispy-repl` (`*crispy*`, comint, colon commands). `cmacs-scratchpad-mode` (auto in `*scratch*` and Doom scratch, per `cmacs-scratchpad-buffer-regexp`) evaluates `%crispy` and `%bacon` blocks with `C-c C-c` (`cmacs-scratchpad-eval-block`); `C-c C-k` clears output. Scratchpad and REPL share state.

```elisp
;;; -*- lexical-binding: t; -*-
(crispy-eval "int main() { return 42; }")                 ; => 42

(crispy-repl-eval-string "int sq(int x){return x*x;}")    ; preamble
(crispy-repl-eval-string "sq(7)")                         ; => "=> 49\n"

;; Read an Emacs variable from C through libcmacs-api.
(crispy-eval-string "
#include <cmacs-api.h>
#include <stdio.h>
int main() {
    CmacsApi *api = cmacs_api_new(NULL);
    gchar *val = NULL;
    cmacs_get(api, \"fill-column\", &val);
    printf(\"%s\", val);
    g_free(val);
    cmacs_api_free(api);
    return 0;
}")                                                       ; => "80"
```

Command line (no editor, checked before any Emacs init):

```bash
emacs --crispy -i 'g_print("hi\n");'                 # bare statements, wrapped in main()
echo '1 + 2' | emacs --crispy                         # piped stdin: REPL semantics, quiet
emacs --crispy script.c arg1; echo $?                 # full TU with main(); exit code propagates
emacs --crispy                                        # tty: terminal C REPL
```

In `--crispy` mode no Emacs is running, so the DIRECT transport is unavailable; libcmacs-api falls back to FD/D-Bus and can reach a separately running cmacs.

For anything nontrivial inside cmacs, crispy C is a first-class alternative to a large blob of Elisp.

## bacon: the embedded shell (`cmacs/bacon/`, `deps/bacon`)

bacon runs as a forked child of Emacs ("fork-of-self" `--bacon` mode) talking length-prefixed JSON over a socketpair; interactively it is rendered in vterm.

| DEFUN | Use |
|-------|-----|
| `(bacon-start)` / `(bacon-stop)` / `(bacon-running-p)` | lifecycle |
| `(bacon-eval COMMAND)` | `(EXIT-CODE . OUTPUT)`, stdout+stderr captured; auto-starts |
| `(bacon-eval-c CODE)` | run a C block in bacon via crispy; `(EXIT-CODE . OUTPUT)` |
| `(bacon-complete PREFIX)` | builtins, aliases and programs starting with PREFIX |
| `(bacon-environment)` | exported variables alist, plus `"?"` (last status) |
| `(bacon-source FILE)` | source a script (used for `~/.config/cmacs/init.bacon`) |
| `(bacon-alias NAME EXPANSION)` | define an alias |
| `(bacon-get-prompt)` | current prompt |

The shell behind these DEFUNs runs inside Emacs: `exec`, `trap ... SIGNAL` and `kill $$` are refused (status 126; `(exec CMD)` in a subshell is fine), `cd`/`umask` persist in the shell only. `emacs --bacon` and `M-x bacon` are their own processes and have no such limits. bacon 0.5 has `+=`, `declare -i`, `let`, here-documents, `read -a -d -s -u` and commands over several lines as bash has them; `exec >file` moves the shell's own descriptors, and never the editor's.

`M-x bacon` opens an interactive shell (sets `CMACS_MODULE_DIR` itself). `just run` then `M-x bacon` is the dev path.

```elisp
;;; -*- lexical-binding: t; -*-
(pcase-let ((`(,code . ,out) (bacon-eval "ls -1 ~/Documents | head -3")))
  (if (zerop code)
      (message "files:\n%s" out)
    (message "bacon failed (%d): %s" code out)))

(bacon-alias "gs" "git status")
```

Command line:

```bash
emacs --bacon -c 'echo hello'; echo $?     # one command, exit status
echo 'echo from a pipe' | emacs --bacon     # piped: quiet batch
emacs --bacon /tmp/setup.bacon              # source a script, exit with its status
CMACS_MODULE_DIR=$PWD/cmacs/bacon/modules src/emacs --bacon   # with the cmacsgi builtin
```

Batch modes still register builtins, load modules and source `~/.baconrc`.

### Builtins that control the editor

- `cmacsgi` (module `cmacs_gi.so`, loaded from `$CMACS_MODULE_DIR`; "command not found" means the env var is unset). 50+ commands over libcmacs-api: `buf list|show|create|kill|save|switch|info|rename`, `open`, `save`, `close`, `recent`, `insert`, `delete`, `line`, `append`, `point`, `goto`, `search`, `replace`, `occur`, `win list|split|close|only|next|balance`, `set`, `get`, `theme`, `font`, `mode`, `grep`, `find`, `project-root`, `compile`, `next-error`, `diag`, `mark set|list|jump|del`, `copy`, `cut`, `paste`, `clip list`, `vc status|diff|log|blame`, `pkg install|remove|list`, `eval EXPR...`, plus monitor, GI, brigade and C-introspection groups. `cmacsgi help [COMMAND]`.
- `pod` — podomation engine control (`pod start|stop|status|modules|pods|stats|eval|load|repl`).

```bash
# ~/.config/cmacs/init.bacon (sourced after init.el when cmacs-config-load-bacon)
cmacsgi set inhibit-startup-screen t
cmacsgi theme modus-vivendi
alias e="cmacsgi open"
```

## libcmacs-api (`cmacs/api/`, `libcmacs-api.so`)

Shared C library used by crispy scripts (DIRECT), the bacon `cmacsgi` builtin (FD), and any external program (D-Bus to `org.cmacs.Editor1`). Include `<cmacs-api.h>`, link `-lcmacs-api`. Transport is auto-detected in that order.

| High-level call (all return 0 on success) | Effect |
|-------------------------------------------|--------|
| `cmacs_api_new (GError **)` / `cmacs_api_free (api)` | handle lifecycle |
| `cmacs_set (api, var, value)` | `(setq VAR VALUE)`; numbers, `t`, `nil` pass through, else quoted string |
| `cmacs_get (api, var, &out)` | printed value into `out` (caller `g_free`s) |
| `cmacs_eval (api, elisp)` | evaluate a form |
| `cmacs_open (api, path)` / `cmacs_message (api, text)` | FindFile / echo area |
| `cmacs_theme`, `cmacs_font`, `cmacs_mode`, `cmacs_pkg_install`, `cmacs_pkg_remove` | convenience |

Low level: `cmacs_api_transport_new`, `cmacs_api_transport_call`, `cmacs_api_eval_print`, `cmacs_api_eval_quiet`, `cmacs_api_set_direct_dispatch` (the `CmacsApiDirectDispatch` table: `eval`, `find_file`, `message`, `gi_require`, `gi_call`, `gi_list_functions`, pointing at `cmacs-eval-dispatch.c`).

Top-level `make` rebuilds `libcmacs-api.so` and the bacon modules when their sources changed. To build only them after editing `cmacs/api/` or `cmacs/bacon/modules/`:

```bash
make -C cmacs/api all
make -C cmacs/bacon/modules BACON_DIR="$PWD/deps/bacon" API_DIR="$PWD/cmacs/api"
just verify-fresh --only 'api-so,bacon-modules'    # confirm
```

## Remote equivalents

| Surface | crispy | bacon |
|---------|--------|-------|
| MCP | `crispy_eval` `{"code": "..."}` (exit code) | `bacon_eval` `{"command": "..."}` |
| emacsctl | `emacsctl crispy eval ...`, `emacsctl crispy run ...`, `emacsctl repl --lang crispy` | `emacsctl bacon eval ...`, `bacon eval-c`, `bacon complete` |
| D-Bus | `org.cmacs.Editor1.Crispy` | `org.cmacs.Editor1.Bacon` |

```json
{"name": "bacon_eval", "arguments": {"command": "uname -r"}}
```

Under a live `--gowl` session these run on the compositor thread: keep them short and non-blocking.

## Read more

- `doc_org/cmacs/crispy.org`
- `doc_org/cmacs/bacon.org`
- `doc_org/cmacs/cmacsgi.org`
- `doc_org/cmacs/api.org`
- `doc_org/cmacs/cintrospect.org`
