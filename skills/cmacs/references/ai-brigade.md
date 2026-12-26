# ai-brigade — the AI fabric

Publish capabilities, run agents, search memory, schedule work and undo agent actions; one registry feeds every surface.

## Mental model

- One `cmacs-brigade-deftool` form = an in-process agent tool + an MCP tool (wire name is snake_case: `project-write-file` -> `project_write_file`) + a D-Bus `org.cmacs.Editor1.Tools.Call` target + an `emacsctl tool GROUP VERB` subcommand + optionally a right-click menu entry.
- Every call, whatever surface it came from, goes through `cmacs-brigade-call-tool` / `cmacs-brigade-call-tool-async`. That is where gates, confirmation and the undo/action log hook in.
- The Lisp registry is mirrored into C (`cmacs-brigade--mirror-put`) for MCP publication and the allowlist gate. Shipped families are listed in `cmacs-capability-migrated-families`.
- A tool body never blocks: under `--gowl` it runs on the compositor thread. Long work uses `:async t` and calls `done`.

## `cmacs-brigade-deftool` syntax

```
(cmacs-brigade-deftool NAME DESCRIPTION
    ((PNAME TYPE DOC [:optional t] [:default V] [:enum (...)] [:items T] [:properties (...)]) ...)
  [:group SYM] [:destructive t] [:confirm 'ask|'always] [:async t] [:timeout SECS]
  [:menu t|'(region file ...)] [:menu-label STR] [:surfaces '(mcp dbus cli menu ...)]
  [:cli "GROUP VERB"] [:returns 'string|'json] [:example STR] [:aliases '(old-name)]
  [:undo FN-SYMBOL | FORM | 'irreversible | '(irreversible "REASON")]
  BODY...)
```

| Key | Rule |
|-----|------|
| `:group` | allowlist vocabulary; an agent can be granted a whole group (`memory`, `agent`, `buffer`, `project`, `action` ...) |
| `:destructive` | an in-process agent gets it only when its `tools:` names it, never through `*` or a group; kept off `dbus`/`cli` surfaces unless `:surfaces` lists them |
| `:confirm` | `ask` or `always`; resolved by `cmacs-brigade-auto-approve` (default `t` = approve all) or an approval handler. RPC dispatch binds `inhibit-interaction`, so it never prompts — it refuses |
| `:async` | body gets `done` in scope; call `(funcall done RESULT-STRING)` |
| array/object params | body receives a list / an alist with symbol keys |
| `:menu` | first param receives the clicked target as text, so it cannot be array/object |
| Re-registering | replaces by name, so reloading init is idempotent. Remove with `cmacs-brigade-unregister-tool` |

### `:undo` — mandatory decision for every destructive tool

A test refuses a destructive tool without an undo decision; at runtime it is logged as "irreversible: no undo declared". Forms:

| Form | Meaning |
|------|---------|
| `'my-capture-fn` | called BEFORE the handler with the handler's arguments; returns an undo record, `nil` (nothing to undo) or `irreversible` |
| `(cmacs-brigade-undo-buffer-record buffer)` | a FORM, evaluated with params bound, before BODY |
| `'(irreversible "REASON")` | the user reads REASON in the action log |

Record builders in `cmacs-brigade-undo.el`: `cmacs-brigade-undo-buffer-record`, `cmacs-brigade-undo-created-buffer-record`, `cmacs-brigade-undo-killed-buffer-record`, `cmacs-brigade-undo-point-record`, `cmacs-brigade-undo-file-record`, `cmacs-brigade-undo-window-record`. Shipped capture functions live in `lisp/cmacs/cmacs-brigade-undo-capture.el` (e.g. `cmacs-brigade-undo-capture-buffer-text`, `cmacs-brigade-undo-capture-project-write`, `cmacs-brigade-undo-capture-file-arg`). A capture that signals never fails the call; the entry becomes irreversible.

### Example 1 — a destructive tool with an undo (shape of shipped `project-write-file` / `set-buffer-content`)

```elisp
;;; -*- lexical-binding: t; -*-
(require 'cmacs-brigade-registry)
(require 'cmacs-brigade-undo)

(cmacs-brigade-deftool notes-append-line
  "Append one line to an org file under ~/Documents/notes.  Use for
quick captures; the path is relative to the notes root and cannot
escape it."
    ((path string "File path relative to the notes root")
     (line string "Text to append, without a trailing newline"))
  :group 'notes :destructive t :confirm 'ask
  ;; FORM: evaluated with PATH bound, BEFORE the body.  The file record
  ;; restores the previous contents (or trashes a file the call created)
  ;; and refuses if the file changed since (sha256 mismatch).
  :undo (cmacs-brigade-undo-file-record
         (expand-file-name path "~/Documents/notes/"))
  (let* ((root (file-truename "~/Documents/notes/"))
         (target (expand-file-name path root)))
    (unless (string-prefix-p root (file-truename target))
      (error "path escapes the notes root: %s" path))
    (with-temp-buffer
      (insert line "\n")
      (append-to-file (point-min) (point-max) target))
    (format "appended to %s" target)))
```

Irreversible variant (shape of shipped CAD/gnuseye tools):

```elisp
(cmacs-brigade-deftool print-receipt
  "Print TEXT on the thermal printer."
    ((text string "What to print"))
  :group 'notify :destructive t :confirm 'ask
  :undo '(irreversible "paper that has been printed cannot be taken back")
  (call-process "receipt-print" nil nil nil text)
  "printed")
```

## Agents, workers, isolation

- Agent definition = markdown + YAML frontmatter (`name`, `description`, `model`, `fallback-model`, `tools`, `isolation`, `worker`, `budget-usd`, `max-turns`, `emits`). Search path `cmacs-brigade-agent-path`: shipped -> `~/.config/cmacs/brigade/agents/` -> `~/.claude/agents/` (read-only import) -> `<project>/.cmacs/agents/` (wins).
- Shipped agents: `general` (the default for an unqualified spawn), `researcher`, `librarian` (notes only, read-only), `critic`.
- `M-x cmacs-brigade-agent-reload` rescans; `M-x cmacs-brigade-new-agent` scaffolds; `M-x cmacs-brigade-list-tools` lists the registry.
- From Lisp: `cmacs-brigade-register-agent` (`:name :prompt :model :tools :isolation :worker :budget-usd :max-turns :emits ...`), `cmacs-brigade-register-worker` (`:start :poll :cancel ...`), `cmacs-brigade-register-isolation` (`:prepare :teardown`). Other registries: `-memory-source`, `-deliverable`, `-panel`, `-notifier`, `-client`, `-context-provider`.
- Workers: `claude-code` (default, `cmacs-brigade-claude-program`), `opencode`, `codex` (`cmacs-brigade-codex-program`, `cmacs-brigade-codex-sandbox`), `inproc`. Defaults: `cmacs-brigade-default-model`, `cmacs-brigade-default-budget-usd`, `cmacs-brigade-max-concurrent`. Unpriced spend is shown as unpriced, never as free.
- `worktree` isolation branches the repository of the task's `:CWD:`. Teardown keeps the worktree and its `brigade/ID` branch when the tree is dirty or has commits no other branch has, and says where in the task's log; otherwise both go. Merge the branch to have the work and let it be cleaned up.

## Scoped sockets and the MCP relay

- A CLI agent is provisioned (`cmacs-brigade-host-provision`) with an MCP config naming `emacs --mcp-relay`; the server is named `cmacs-brigade`, not `cmacs`.
- The relay talks to a per-agent socket from `(cmacs-brigade-scope-open ALLOWLIST &optional TASK)` (close: `cmacs-brigade-scope-close`, list: `cmacs-brigade-scope-list`). The C gate enforces the allowlist server-side; the relay (no Lisp VM) re-filters tools/resources/prompts as defence in depth. TASK is held server-side, never read from the client.
- Gates: `cmacs-brigade-restrict-privileged-tools` and `cmacs-brigade-block-recursive-tools` (C `DEFVAR`s). Check with `cmacs-brigade-tool-allowed-p`, `cmacs-brigade-tool-privileged-p`, `cmacs-brigade-allowlist-expand`. The privileged set (never through a group) includes `eval`, shells, `send_keys`, `gsurf_eval_js`, `gowl_spawn`, `stage_spawn`, `desktop_launch`, `lql_query`, `lql_watch`, `lql_chart`, `cad_eval`, `cad_set_source`, `cad_patch_source`, `schedule_create`, `podomation_emit_event`.
- Never widen an agent's allowlist to work around a refusal; ask the user.

## Driving agents (MCP)

| Tool | Use |
|------|-----|
| `agent_providers`, `agent_models` | discover before choosing `model` (`provider/model`) |
| `agent_spawn` | `task` (standalone instruction), `agent`, `model`, `title`. Returns an id immediately; destructive + confirm (spends money) |
| `agent_status`, `agent_result`, `agent_list`, `agent_log` | poll, collect, inspect |
| `agent_send`, `agent_inbox`, `agent_cancel`, `agent_close`, `agent_drop` | mailbox: steer a running/parked conversation, end it |

```json
{"name": "agent_spawn",
 "arguments": {"task": "Summarise every note under 01_projects/personal tagged :cmacs: changed this week; cite paths.",
               "agent": "librarian", "title": "weekly cmacs digest"}}
```

An agent can cancel, send to, drop from or close only what it spawned (and what that spawned); the user and external clients are not limited. `agent_spawn` records its caller as parent, so `cmacs-brigade-subagent-max-depth` applies. Naming another agent is delegation: the run gets that agent's own tools, so grant `agent_spawn` and `schedule_create` only to agents that may use every defined agent. `web_research`, `web_lql` and `lql_query` are asynchronous; `project_grep` stays inside the workspace.

Spawn several, then poll `agent_status`; do not spawn one and sit waiting. `agent_spawn` is destructive, so it is not published on `emacsctl tool` (only `agent list/models/providers/result/status` are).

## Memory

- Flat mmap'd fp16 index over `cmacs-brigade-memory-roots`; enable with `cmacs-brigade-memory-enabled`. Embeddings via `cmacs-brigade-embed-backend` / `cmacs-brigade-embed-endpoint` / `cmacs-brigade-embed-model`.
- Build: `M-x cmacs-brigade-memory-build` (async; `cmacs-brigade-memory-build-status`, `-build-cancel`). Incremental: `cmacs-brigade-memory-update-files`. Inspect: `M-x cmacs-brigade-memory-find`, `M-x cmacs-brigade-memory-stats`.
- Lisp: `(cmacs-brigade-memory-search QUERY &optional K)`. MCP: `memory_search` (`query`, `k` default 8), `memory_get`, `memory_stats`, `memory_info`. CLI: `emacsctl tool memory search --query "..."`.
- Search memory before answering anything about the user's own decisions/projects.

## Plans, dashboard, deliverables

- A plan is an org file: a headline with `:AGENT:` or the `:brigade:` tag is a task; body = prompt; `:MODEL: :BUDGET: :TOOLS: :ISOLATION: :DEPENDS:` are intent (org-owned); `:BRIGADE-*:` are runtime (C-owned, never edit them). TODO keyword is a command: `NEXT` queues a draft. Text an agent supplies is stored as fixed-width lines under `:BRIGADE-BODY:`, verbatim: it cannot create headlines, properties or keywords.
- `M-x cmacs-brigade-plan-create`, minor mode `cmacs-brigade-plan-mode`, `M-x cmacs-brigade-plan-lint`, `M-x cmacs-brigade-plan-restore`; Lisp `cmacs-brigade-plan-append-task`; dir `cmacs-brigade-plan-directory`.
- `M-x cmacs-brigade` / `M-x cmacs-brigade-dashboard`: live view (a projection; add sections with `cmacs-brigade-register-panel`).
- Deliverables: `deliverable_emit` MCP tool; `M-x cmacs-brigade-deliver-list`; `cmacs-brigade-register-deliverable`.

## Scheduling

Schedules are org headlines tagged `:brigade_schedule:` in `cmacs-brigade-schedule-file` (default `schedules.org` in the plan dir) with `:CRON:` (5-field, `@daily`, `@every 30m`), `:AGENT: :MODEL: :TOOLS: :BUDGET:`. Commands: `M-x cmacs-brigade-schedules`, `M-x cmacs-brigade-schedule-run-now`, `M-x cmacs-brigade-schedule-from-prompt`. MCP: `schedule_preview` (always preview first — hour/minute swaps are the classic bug), `schedule_create` (`title cron prompt agent model tools budget`; cannot name tools its caller lacks), `schedule_list`, `schedule_set_enabled`, `schedule_delete`. Missed runs: `cmacs-brigade-schedule-catchup`.

```json
{"name": "schedule_preview", "arguments": {"cron": "0 8 * * 1-5", "count": 3}}
```

## Notifications, GenMail

- `cmacs-brigade-notify-enabled`, routes `cmacs-brigade-notify-routes`, away digest (`cmacs-brigade-notify-away-seconds`), `cmacs-brigade-notify-status`; custom sinks via `cmacs-brigade-register-notifier`.
- GenMail (mu4e triage): `M-x cmacs-brigade-genmail-triage`, `M-x cmacs-brigade-genmail-briefing`, `cmacs-brigade-genmail-triage-model`; MCP `mail_search`, `mail_read`.

## Undo and the action log

- In-memory ring (`cmacs-brigade-undo-log-size`, 200) of every destructive call: id, caller, surface, tool, args, record, state (`done undone failed-to-undo irreversible stale nothing-to-undo`).
- Human: `M-x cmacs-brigade-undo` (C-u N for N), `cmacs-brigade-undo-task`, `cmacs-brigade-undo-agent`, `M-x cmacs-brigade-actions` (log buffer); gowl key `cmacs-brigade-undo-key` = `Super+Ctrl+z` (bound by `cmacs-brigade-undo-setup`). Buffer edits are also one `C-/` in the buffer.
- Agent: `action_log` (`limit`, `all`) and `action_undo` (`id` or `count`). An agent undoes only its own actions.
- Staleness: an undo refuses if the world changed since (user edited the region, file hash differs) or a newer action touched the same object — undo newest first. `cmacs-brigade-undo-force` is user-only; never ask for it on the user's behalf.

```json
{"name": "action_log", "arguments": {"limit": 5}}
{"name": "action_undo", "arguments": {"id": 42}}
```

## Capability registry and diagnosis

- `(cmacs-capability-describe)`, `(cmacs-capability-describe-tool "memory_search")`, `M-x cmacs-capability-doc` (org rendering of this session's registry).
- `capability_doctor` (MCP, always listed) / `M-x cmacs-capability-doctor`: which tool families loaded, which failed and why, whether the C mirror agrees. Run it first when a tool is missing.
- D-Bus: `org.cmacs.Editor1.Tools` `List`/`Describe`/`Call(name, json)`; errors `NoSuchTool`, `NotOnSurface`, `BadArguments`, `ToolFailed`, `Timeout`. CLI: `emacsctl tool list`, `emacsctl tool describe NAME`, `emacsctl tool call NAME --json '{...}'`.

```bash
src/emacsctl tool describe memory_search
src/emacsctl tool memory search --query "why did gowl drop the lock in gowl-stop"
```

## Rules for agents

- Never eval against a live `--gowl` session to inspect the registry; use `capability_doctor` or read source.
- Every new destructive tool declares `:undo`. Prefer a real inverse; `irreversible` needs a reason a human understands.
- Never splice caller text into Lisp forms; parameters arrive as values.
- Do not raise budgets, widen allowlists or set `cmacs-brigade-auto-approve` for the user.

## Read more

- doc_org/cmacs/ai-brigade/index.org
- doc_org/cmacs/ai-brigade/extending.org
- doc_org/cmacs/ai-brigade/agents.org
- doc_org/cmacs/ai-brigade/mcp.org
- doc_org/cmacs/ai-brigade/mailbox.org
- doc_org/cmacs/ai-brigade/memory.org
- doc_org/cmacs/ai-brigade/plan.org
- doc_org/cmacs/ai-brigade/dashboard.org
- doc_org/cmacs/ai-brigade/scheduling.org
- doc_org/cmacs/ai-brigade/notifications.org
- doc_org/cmacs/ai-brigade/deliverables.org
- doc_org/cmacs/ai-brigade/genmail.org
- doc_org/cmacs/ai-brigade/troubleshooting.org
- doc_org/cmacs/cmacs-brigade-undo.org
- doc_org/cmacs/cmacs-brigade-desktop.org
- doc_org/cmacs/cmacs-capability.org
- doc_org/cmacs/cmacs-capability-reference.org
