# LQL in cmacs

Query files, git, the journal, SQL, Kubernetes and the editor's own state from inside cmacs; watch, chart and dashboard the results. For the language itself (stages, functions, `chart`, `forecast`), load the separate `lql` skill.

## Facts to hold

- Gate: `--with-cmacs-lql` (default set, needs `--with-cmacs-glib`); Lisp check `IS-CMACS-LQL`.
- Links `liblql-1.0.a` (language) + `liblql-tools.a` (every source the `lql` CLI has: files, `git_log`, `exec`, `journal`, coredumps, k8s, `sql`).
- One `LqlEnvironment` per process, built lazily on first query.
- Queries run one at a time on a worker thread, never the editor thread. Elisp sources are snapshotted to JSON on the Lisp thread *before* submit, only when the query names them, and dropped when it ends. A query that may name a source (even in a comment or an escape) counts as reading it, for redaction.
- Editor helpers (completion, hover, explain, format) only try the lock and signal `cmacs-lql-busy` — the editor never waits.
- LQL has no write statement, but it is **not a sandbox**: `exec` runs programs with the user's rights. Treat `lql_query` / `lql_chart` like shell access.
- **NULL is three-valued**: `x != null` is never true. Use `is_not_null(x)` / `is_null(x)`.
- A `Duration` is microseconds in a result and seconds in a source's rows.

## Surfaces

| Surface | Name | Notes |
|---|---|---|
| Command | `cmacs-lql-query` | Read a query, show the grid |
| Command | `cmacs-lql-repl` | Async REPL; `:sources`, `:explain Q`, `:chart K`, `:watch I`, `:grid` |
| Grid mode | `cmacs-lql-results-mode` | Shared with libresearch; `RET` visit, `F` narrow, `R` refine locally (`fetch results \| ...`), `E` export, `C` chart, `f`/`A`/`P` forecast/anomalies/changepoints, `C-c C-k` cancel |
| `.lql` files | `lql-mode` + eglot | `C-c C-c` `cmacs-lql-run-at-point`, `C-c C-e` `cmacs-lql-explain-at-point`, `C-c C-t` `cmacs-lql-toggle-target` (local/libresearch) |
| Brigade/MCP | `lql_query`, `lql_sources` | `query`, optional `max_rows` (default 100, max 2000), `chart` |
| MCP (C) | `lql_chart` | PNG; kinds are `cmacs-lql-chart-kinds`, statistics ones (`qq density errorbar residual roc scree survival forest`) included; `query`, `theme`, `width`, `height` |
| Brigade | `lql_watch`, `lql_unwatch`, `lql_watches` | Agent-owned watches; see below |
| D-Bus | `org.cmacs.Editor1.Lql` | `Query`, `QueryJson`, `Chart`, `Explain`, `Sources`; bad query = reply starting `error: ` |
| CLI | `emacsctl lql query\|json\|chart\|explain\|sources` | Against a running cmacs |

## Editor sources

| Source | Rows |
|---|---|
| `buffers` | name, file, directory, mode, size, modified, read_only, visible, process, hidden |
| `windows` | frame, buffer, width, height, selected, dedicated, point |
| `processes` | name, pid, status, type, command, buffer |
| `recentf`, `kill_ring`, `bookmarks` | as named (`kill_ring` text capped by `cmacs-lql-kill-ring-max-chars`) |
| `org_headings` | `org-agenda-files`, bounded by `cmacs-lql-org-max-files` |
| `gowl_clients` | client, app_id, title, pid, tags, floating (only under `--gowl`) |
| `notes`, `note_headings`, `note_links`, `note_properties` | PARA repo (`cmacs-lql-notes.el`) |
| `activity` | journal spans; gated for agents by `cmacs-journal-expose-to-agents` |
| `clawt_*` | clawtilla cache; agents see nothing unless `cmacs-clawtilla-lql-expose-to-agents` |

Notes root: `cmacs-para-roots` (shared with roamgraph/secondbrain); override for LQL only with `cmacs-lql-notes-directories`. `M-x cmacs-lql-notes` offers named queries (inbox triage, stale projects, open TODOs, orphans, broken links). `cmacs-lql-notes-backlinks` lists links into the current note. Remote (Tramp) link targets are never checked.

### Define a source

```elisp
;;; -*- lexical-binding: t; -*-
(cmacs-lql-define-source
 "features"
 '(("name" string) ("autoloaded" boolean))
 (lambda ()
   (mapcar (lambda (f)
             (list :name f
                   :autoloaded (and (autoloadp (symbol-function f)) t)))
           features))
 "Loaded Lisp features.")
```

- Name `[A-Za-z_][A-Za-z0-9_]*`; cannot shadow a built-in/tool source (dropped with a warning).
- Types: `string int double boolean timestamp duration array record any`.
- Rows are plists or alists; missing columns are NULL. A signalling function costs only that source's rows.
- Optional generation function via `cmacs-lql-set-source-generation` lets watches skip unchanged ticks.
- Optional 5th arg: column redaction roles (see `cmacs-redact`); e.g. `'(("mount" . plain))`.

## Lisp API

| Function | Use |
|---|---|
| `cmacs-lql-run QUERY CALLBACK &rest OPTS` | Async; OPTS `:max-rows :text-width :timeout :max-bytes :chart` |
| `cmacs-lql-run-sync QUERY &rest OPTS` | Blocking, safe inside MCP/D-Bus dispatch |
| `cmacs-lql-payload-table` / `cmacs-lql-parse` | Payload → `(:columns ... :rows ... :total N)` |
| `cmacs-lql-results-visit-functions` | Hook: teach `RET` a new row kind |
| `cmacs-lql-write-environment` | Rewrite the LSP environment file now |

Payloads: `(:ok :json ... :rows N :elapsed S :chart ID)`, `(:error MSG)`, `(:cancelled)`.

```elisp
(cmacs-lql-run "fetch buffers | summarize n = count(), by: mode | chart hbar"
               (lambda (payload)
                 (when-let* ((id (and (eq (car payload) :ok)
                                      (plist-get (cdr payload) :chart))))
                   (cmacs-lql-chart-show (cmacs-lql-chart-adopt id) "*modes*")))
               :chart t)
```

## Watches (`cmacs-lql-watch.el`)

A watch re-runs a query and calls back when its result hash changes. Pure Elisp over `cmacs-lql-run`.

- `(cmacs-lql-watch NAME QUERY &rest OPTS)` / `(cmacs-lql-define-watch NAME QUERY ...)` (init-file form; no-op message without LQL).
- Options: `:every` (s, default 60, floor 5), `:key`, `:max-rows`, `:timeout`, `:event t` (podomation), `:bar`, `:forecast`, `:anomaly`, `:depends`.
- Manage: `cmacs-lql-unwatch`, `cmacs-lql-watch-list`, `cmacs-lql-watch-rows`, `cmacs-lql-watch-run-now`, `M-x cmacs-lql-watches` (list buffer; `s` saves to `cmacs-lql-watch-saved`), `cmacs-lql-watch-restore-saved`.
- Hooks: `cmacs-lql-watch-change-functions` (NAME NEW OLD DIFF), `cmacs-lql-watch-run-functions`.
- Cost rules: skips when engine busy, waits for idle before snapshotting Elisp sources, exponential backoff on errors, caps `cmacs-lql-watch-max` (32) and `cmacs-lql-watch-max-per-owner` (4).
- `:bar` = its own gowl bar slot (string format with `{rows}`, `{total}`, `{COLUMN}`, or a plist / function). **An agent's watch never gets a slot.**

```elisp
(cmacs-lql-define-watch inbox
  "fetch notes | filter para == \"inbox\" | summarize n = count()"
  :every 300 :event t :bar "inbox {n}")
```

Podomation side (`.pod`), one event for every watch, told apart by `event->watch`:

```
pod c = cmacs->new();
c->on_lql_watch where event->watch == "inbox"
    => cmacs->notify("Notes inbox", "now {event->row}");
```

Agent watches (`lql_watch`: `name`, `query`, `every` ≥30 default 120, `key`): die with the task, delivered to its mailbox, max 4 per task; naming a source in `cmacs-lql-watch-agent-gated-sources` (`activity`) is refused while `cmacs-journal-expose-to-agents` is nil.

```json
{"name": "lql_watch", "arguments": {"name": "dead-procs",
  "query": "fetch processes | filter status == \"exit\" | fields name",
  "every": 120, "key": "name"}}
```

### Predictive watches (`cmacs-lql-watch-predict.el`)

```elisp
;; `disks` is not built in: etc/cmacs/examples/lql-examples.el defines it.
(cmacs-lql-define-watch disk
  "fetch disks | fields mount, used_percent"
  :every 600 :key "mount"
  :forecast '(:column "used_percent" :by "mount" :crosses 95 :within "2d"))
```

- `:anomaly '(:column C :time T :by B :direction up :threshold 4)`.
- Silent until `cmacs-lql-watch-predict-min-samples` (12) and MASE ≤ `cmacs-lql-watch-predict-max-mase` (1.2).
- Consumers on `cmacs-lql-watch-prediction-functions`; podomation event `on_lql_prediction` with `:event t`.
- Inspect: `(cmacs-lql-watch-predictions "disk")`; drop samples: `cmacs-lql-watch-forget-samples`.

## Charts

- Grid `C` = `cmacs-lql-results-chart`; any query ending in `chart KIND, x: ..., y: ...` draws above its grid.
- Theme `cmacs-lql-chart-theme` (`emacs` follows the Emacs theme); list with `(cmacs-lql-chart-themes)`.
- `M-x cmacs-lql-chart-this` charts the table at point (Org table, CSV, db result); extend with `cmacs-lql-chart-any-functions`. `M-x cmacs-lql-chart-ask` has a model propose LQL (sees column names/types, never values).
- Lisp: `cmacs-lql-chart-from-rows`, `cmacs-lql-chart-show`, `cmacs-lql-chart-png`.
- Org `#+begin_src lql` blocks: `cmacs-lql-babel-engine` (`auto`/`cmacs`/`program`).
- `lql_chart` runs its **own** redacted query; it never captures a chart already on screen. Too many rows are refused, not started.

```sh
emacsctl lql chart 'fetch buffers | summarize n = count(), by: mode | sort n DESC | chart hbar'
emacsctl lql query 'fetch buffers | filter modified' 20
```

## Dashboards (`cmacs-lql-dashboard.el`)

- `#+begin_lql :live 5m :height 12 :title "..."` blocks in an Org file; `M-x cmacs-lql-dashboard-mode` draws results as overlays. **The file is never written** except by `cmacs-lql-dashboard-snapshot`.
- **Trust model**: nothing runs until the person has read every query and said yes. Trust = hash of file + queries in `cmacs-lql-dashboard-trust-file`, rechecked every tick; editing a query revokes it. **No yes is possible from an agent / RPC context** — do not try to enable a dashboard on the user's behalf.
- Other commands: `cmacs-lql-dashboard-refresh`, `cmacs-lql-dashboard-insert`, `cmacs-lql-dashboard-forget`; `cmacs-lql-dashboard-auto` (off by default) only re-enables already-trusted files.

## Agent rules

1. Prefer `lql_query` with a small `max_rows` and `summarize` over fetching raw rows.
2. Run `lql_sources` before guessing a source name.
3. On a `--gowl` session, never fire heavy queries through `emacsctl eval`; use `lql_query` / `emacsctl lql`, which run on the worker.
4. Expect `activity` and `clawt_*` to return nothing to you unless the user opted in — that is policy, not a bug.

## Read more

- doc_org/cmacs/lql.org
- doc_org/cmacs/cmacs-lql-watch.org
- doc_org/cmacs/lql-charts.org
- doc_org/cmacs/lql-dashboards.org
- etc/cmacs/examples/lql-examples.el
- etc/cmacs/examples/lql-dashboard.org
- doc_org/cmacs/cmacs-redact.org
