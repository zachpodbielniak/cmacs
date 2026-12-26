# Driving a running cmacs

The four control surfaces (MCP, emacsctl, D-Bus, Elisp eval), how to connect to each, and the safety rules that keep you from crashing the user's desktop.

## SAFETY FIRST: a `--gowl` instance IS the desktop

A cmacs started with `--gowl` is the Wayland compositor. Every eval (MCP `eval`, `emacsctl eval`, D-Bus `Eval`) runs synchronously on the compositor's main thread. A blocking or erroring eval can freeze or kill the whole session and every app in it (this has happened).

Rules when a `--gowl` session may be live:

1. Only tiny, O(1), read-only evals. Never `mapatoms`, unbounded loops, anything that walks all buffers/symbols, or `(gowl-list-modules)`.
2. Never eval something that can signal mid-compositor.
3. Prefer static source reading over live probing.
4. If runtime state is genuinely needed, hand the user a one-liner to run and paste back.
5. For anything heavier, use the rig (a private headless `cmacs --gowl`; see `testing-debugging.md`) or a plain `src/emacs -Q --batch`.
6. Never kill by pattern (`pkill -f`, `killall`); kill the PID you started.

Detect it first: `emacsctl instances` / `emacsctl describe instance`, or `(gowl-running-p)` (O(1)).

## Built-in protections (know them, do not fight them)

- **No prompting from RPC.** `cmacs_dispatch_eval` binds `inhibit-interaction` to `t`: a form that reaches a minibuffer prompt gets an `inhibited-interaction` error instead of wedging a recursive edit. Only MCP `send_keys` re-enables interaction (with a timeout).
- **Escaping.** Every RPC string spliced into Lisp goes through `cmacs_dispatch_lisp_escape` and is `read` inside the `condition-case`.
- **Scoped sockets for agents.** `(cmacs-brigade-scope-open ALLOWLIST)` opens a per-agent MCP socket serving only the allowlisted tools (gate enforced in C, also filters resources/prompts); `cmacs-brigade-scope-close`, `cmacs-brigade-scope-list`. Brigade CLI agents reach it through `emacs --mcp-relay` (scoped by `CMACS_BRIGADE_ALLOW`).
- **Redaction.** `lisp/cmacs/cmacs-redact.el` applies the journal's filter rules to every model-facing surface (tool calls, RPC dispatch): `cmacs-redact-window`, `cmacs-redact-buffer-p`, `cmacs-redact-url`, `cmacs-redact-text`. Fails closed; never says which rule matched. Sensitive variables are refused with a fixed sentence. Code reached from the user's own key that composes text for a model must wrap in `cmacs-redact-as-model`.
- **Undo.** Destructive registry tools declare `:undo`; `action_log` / `action_undo` (MCP) let an agent undo only its own actions.
- **Media spend gate** is in C: a paid media submit needs a one-time human approval; never add a second submit path.

## Which surface when

| Need | Use | Why |
|------|-----|-----|
| An AI agent with structured tools | MCP (`cmacs-mcp` shim) | typed tools, resources, prompts; scoped sockets |
| Shell scripts, CI, humans at a terminal, remote host | `emacsctl` | kubectl-style verbs, `-o json/yaml`, contexts, `--host` over ssh |
| Desktop integration, non-Lisp programs, signals | D-Bus `org.cmacs.Editor1.*` | language-neutral, introspectable, `Events` firehose |
| Code already inside Emacs / init | Elisp directly | no RPC at all |
| C program or crispy script | `libcmacs-api` (`cmacs_eval`, ...) | picks DIRECT/FD/D-Bus transport itself |
| Anything the user's live `--gowl` session would have to compute heavily | none — ask the user, or use the rig | see safety rules |

All four derive capability tools from one registry: a `cmacs-brigade-deftool` form is an MCP tool (`snake_case`), a `Tools.Call` on D-Bus, an `emacsctl tool GROUP VERB`, and a row in the generated reference.

## 1. MCP

- Server starts at init on `$XDG_RUNTIME_DIR/cmacs-mcp-PID.sock` (NDJSON over a Unix socket). `(cmacs-mcp-socket-path)`, `(cmacs-mcp-server-p)`, `(cmacs-mcp-session-count)`, `(cmacs-mcp-start)` / `(cmacs-mcp-stop)`; `cmacs-mcp-mode` sends `buffer://` change notifications.
- Clients connect through the `cmacs-mcp` shim (`tools/cmacs-mcp/`), which picks a socket by: `--socket PATH` > `--name NAME` > `$CMACS_MCP_SOCKET` > newest `cmacs-mcp-*.sock`.

```json
{ "mcpServers": { "cmacs": { "command": "cmacs-mcp" } } }
```

Tool families (C-registered core plus registry families): eval (`eval`, `describe_function`, `describe_variable`, `apropos`, `completions`), buffer (`list_buffers`, `get_buffer_content`, `set_buffer_content`, `find_file`, `save_buffer`, ...), window (`list_windows`, `split_window`, ...), input (`send_keys`, `execute_command`), process, debug (`backtrace`, `recent_messages`, `profiler_*`), edit (`edit_buffer`, `replace_in_buffer`, `search_buffer`), project (`project_read_file`, `project_grep`, ...), shell (`bacon_eval`, `crispy_eval`, `podomation_eval_dsl`, `podomation_repl_eval`), gi (`gi_call`, `gi_list_namespaces`, `gi_describe`), gowl (`gowl_list_clients`, `gowl_focused_client`, `gowl_screenshot`, ...), C introspection (`cmacs_c_*`), and registry families: ai/agent/media/lql/calc/db/gsurf/secondbrain/speech/stage/desktop/context/podomation/....

Health check: call `capability_doctor` (MCP) or `M-x cmacs-capability-doctor`. A registry family that failed to load is announced there and in the MCP `instructions`, never silently missing.

```json
{"name": "eval", "arguments": {"expression": "(emacs-version)"}}
{"name": "gi_call", "arguments": {"namespace": "GLib", "function": "get_user_name"}}
{"name": "podomation_control", "arguments": {"action": "status"}}
```

Resources: `buffer://{name}`, `file://{path}`, `messages://`, `variable://{name}`. Prompts: `debug_session`, `code_review`, `gowl_layout`, `automation_author`.

## 2. emacsctl (`src/emacsctl`, alias `cmacsctl`)

Standalone D-Bus client; links no Emacs objects. `emacsctl --help`, `emacsctl GROUP --help`.

| Global option | Meaning |
|---------------|---------|
| `-c, --context=NAME` | named context from `~/.config/cmacs/emacsctl.yaml` (`$EMACSCTL_CONFIG`, `--config`) |
| `--instance=SEL` | `<pid>`, `primary`, or `auto` (newest) |
| `--host=user@machine` | remote editor over ssh (runs `emacsctl proxy` on the far side) |
| `-o, --output=` | `table`, `json`, `yaml`, `raw` |
| `-w, --watch`, `--timeout=SECS` | stream / RPC timeout (default 30) |

Top-level commands: `version instances eval logs repl events completion message find-file tool`. Groups: `get describe watch events config buffer edit file nav search vc project clip bookmark pkg var input window process debug c text crispy bacon eshell ai brigade gsurf gnuseye pod video audio speech lrg calc db lql logs compositor monitor sb tool`.

```bash
emacsctl instances
emacsctl get buffers -o json
emacsctl eval '(emacs-version)'              # tiny, read-only: safe under --gowl
emacsctl compositor focused                  # gowl: focused client
emacsctl logs -f                              # follow *Messages*
emacsctl tool list                            # every registry capability on the cli surface
emacsctl --host user@laptop get buffers       # remote over ssh
emacsctl config init && emacsctl config use-context laptop
# A bad value or a word too many exits 2 and sends nothing: quote values with spaces.
# A verb that could not do it prints false and exits 1; `buffer exists` just answers.
```

A verb aliased to a registry tool falls back to the old D-Bus method only when the tool provably never started (`NoSuchTool`, `NotOnSurface`, `BadArguments`, unknown interface).

## 3. D-Bus

- Bus names: well-known `org.cmacs.Editor` (first instance wins) and per-PID `org.cmacs.Editor.Pid<N>` (always; `M-x bacon` exports it to its child shell as `$CMACS_DBUS_NAME`). From Lisp: `(cmacs-dbus-name)`, `(cmacs-dbus-well-known-name)`, `(cmacs-dbus-per-pid-name)`; started by `cmacs-dbus-start`.
- Object path `/org/cmacs/Editor`. Back-compat interface `org.cmacs.Editor1`: `Eval`, `FindFile`, `Message`, `GiRequire`, `GiCall`, `GiListFunctions`.
- Generic `org.cmacs.Editor1.Tools`: `List() -> s`, `Describe(s) -> s`, `Call(s name, s json_args) -> s`. Strict argument validation; errors `org.cmacs.Editor1.Error.{NoSuchTool,NotOnSurface,BadArguments,ToolFailed,Timeout,ServiceStopped}`. `:confirm` tools obey `cmacs-brigade-auto-approve`, never prompt.
- Per-area interfaces (MCP parity): `Instance`, `Log`, `Events`, `Watch`, `BufferManager`, `WindowManager`, `FrameManager`, `Edit`, `Input`, `Debug`, `Crispy`, `Bacon`, `Eshell`, `Ai`, `Brigade`, `Gsurf`, `GnusEye`, `Podomation` (incl. `RunPod`), `Video`, `Audio`, `Speech`, `Lrg`, `Calc`, `Lql`, `DbExplorer`, `SecondBrain`, `Compositor`, `Monitor`, `Clipboard`, `Project`, `ProcessManager`, `VC`, `Text`, `Search`, `Package`, `Nav` — all `org.cmacs.Editor1.<Name>`.

```bash
gdbus call --session --dest org.cmacs.Editor --object-path /org/cmacs/Editor \
    --method org.cmacs.Editor1.Eval '(emacs-version)'
gdbus call --session --dest org.cmacs.Editor --object-path /org/cmacs/Editor \
    --method org.cmacs.Editor1.Tools.Call calc_eval '{"expression":"2/3*4"}'
gdbus list --session | grep -E '^org\.cmacs\.Editor'
```

## 4. Elisp

Inside Emacs (init, `M-:`, a package), call DEFUNs directly — no dispatch, no `inhibit-interaction`. To expose a new capability to every surface at once, define it with `cmacs-brigade-deftool` (see `doc_org/cmacs/cmacs-capability.org`); the tool body must never block (under `--gowl` it runs on the compositor thread), and destructive tools must declare `:undo`.

```elisp
;;; -*- lexical-binding: t; -*-
(cmacs-brigade-deftool word-count
    "Count words in a named buffer."
    ((buffer string "Buffer name"))
  :group 'buffer
  (with-current-buffer buffer
    (number-to-string (count-words (point-min) (point-max)))))
;; -> MCP tool word_count, D-Bus Tools.Call "word_count", an `emacsctl tool` verb
```

## Read more

- `doc_org/cmacs/mcp.org`
- `doc_org/cmacs/cmacs-capability.org`
- `doc_org/cmacs/cmacs-capability-reference.org`
- `doc_org/cmacs/emacsctl/index.org`
- `doc_org/cmacs/emacsctl/commands.org`
- `doc_org/cmacs/emacsctl/config-contexts.org`
- `doc_org/cmacs/emacsctl/ssh.org`
- `doc_org/cmacs/dbus/index.org`
- `doc_org/cmacs/dbus/interfaces.org`
- `doc_org/cmacs/dbus/bus-names.org`
- `doc_org/cmacs/cmacs-redact.org`
- `doc_org/cmacs/cmacs-brigade-undo.org`
