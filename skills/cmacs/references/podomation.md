# podomation inside cmacs

Running the podomation event-automation engine embedded in cmacs: starting it, loading rules, the REPL, the `cmacs`/`gowl` modules, the events cmacs subsystems emit, and how to drive it remotely. For the DSL language itself (pods, `=>` bindings, `where`, pipes, `res`, retry/parallel blocks) load the separate **`podomation-dsl`** skill.

## Model

- `deps/podomation` is a GObject-native automation engine (80+ `.so` modules, DSL, REPL). cmacs embeds it with `pod_engine_start_embedded()` on the existing GLib context — no extra thread or loop (`--with-cmacs-podomation`, `IS-CMACS-PODOMATION`).
- The REPL's engine IS the engine: DEFUNs, the REPL, MCP and D-Bus all share one module manager and pod namespace.
- Two built-in DUAL modules (source + handler) are compiled into temacs: `cmacs` (Emacs events and actions) and `gowl` (compositor events and commands; needs `--with-cmacs-gowl`).
- The engine is never created during C init (pdumper-safe); it starts from Lisp.
- The `cmacs` module's `eval`/`eval_async` handlers post to an idle source, so Lisp never runs inside a GLib dispatch with `waiting_for_input` set.

## Starting and configuring

| Variable | Default | Meaning |
|----------|---------|---------|
| `cmacs-podomation-auto-start` | `nil` | start during init |
| `cmacs-podomation-pod-files` | `nil` | `.pod` files loaded on start |
| `cmacs-podomation-module-dirs` | `nil` | extra module `.so` directories, read at start |

```elisp
;;; -*- lexical-binding: t; -*-
(when (bound-and-true-p IS-CMACS-PODOMATION)
  (setq cmacs-podomation-auto-start t
        cmacs-podomation-pod-files '("~/.config/cmacs/auto.pod")))

;; Or by hand: engine + default hook bridge + pod files.
(cmacs-podomation-start-with-config)

;; Inline DSL, then inspect.
(cmacs-podomation-eval-dsl
 "pod c = cmacs->new();
  c->on_buffer_save where event->major_mode == \"c-mode\"
      => cmacs->compile(\"make -j8\");")
(cmacs-podomation-list-pods)      ; => (("c" . healthy))
(cmacs-podomation-stats)          ; plist :events-dispatched :handlers-called ...
```

## DEFUNs

| Group | Functions |
|-------|-----------|
| Lifecycle | `cmacs-podomation-start`, `-stop`, `-running-p`, `-reload` |
| DSL / pods | `cmacs-podomation-eval-dsl STRING`, `-load-file FILE`, `-list-pods` (alist NAME . STATUS), `-list-modules` |
| REPL | `cmacs-podomation-repl-eval INPUT` -> `(KIND . TEXT)`, `-repl-complete PREFIX`, `-repl-prompt`, `-repl-reset` |
| Context / stats | `cmacs-podomation-set-context ALIST` (exposed as `{context->key}`), `-stats` |
| Events | `cmacs-podomation-emit-event NAME DATA` (DATA = alist of string pairs; reaches every pod of the cmacs module) |
| Run a rule now | `cmacs-podomation-run-pod NAME &optional EVENT DATA`, `cmacs-podomation-pod-events NAME` |

Errors signal `cmacs-podomation-error`. Elisp layer (`lisp/cmacs/cmacs-podomation.el`): `M-x podomation-repl` (comint `*podomation*`, tab completion, `:modules :pods :vars :undef :load :reset :describe :help :quit`), `M-x cmacs-podomation-load`, `cmacs-podomation-start-with-config`, `cmacs-podomation-hook`.

## Hook bridge (Emacs hooks -> events)

Installed by `cmacs-podomation-start`, whoever calls it: `after-save-hook` -> `on_buffer_save` (`buffer_name`, `file_name`, `major_mode`), `kill-buffer-hook` -> `on_buffer_kill`, `after-init-hook` -> `on_after_init`, `after-load-functions` -> `on_after_load`, `pre-command-hook` -> `on_command`, `post-command-hook` -> `on_post_command`, `compilation-finish-functions` -> `on_compile_finish` (`exit_code`). `on_idle` comes after `cmacs-podomation-idle-delay` (30) seconds without input. Any other hook: `(cmacs-podomation-hook "compilation-finish-functions")` emits `on_hook` with `hook_name`; `cmacs-podomation-unhook` undoes it.

## The `cmacs` module

Source events: `on_buffer_save`, `on_buffer_kill`, `on_idle`, `on_command`, `on_after_init`, `on_after_load`, `on_post_command`, `on_buffer_create`, `on_window_focus`, `on_region_change`, `on_compile_finish`, `on_hook`. All data are string-valued `a{sv}`.

Handlers include Lisp eval (`eval`, `eval_async`), buffer actions/queries (`buffer_name`, `save_all`, `find_file`, ...), `compile`, `shell_command`, `append_file`, clipboard, pure-C file ops, and `notify`. Handlers that use Lisp run on the main thread. `cmacs->new("org.cmacs.Editor.PidN")` targets another editor by D-Bus name.

## The `gowl` module (under `--with-cmacs-gowl`)

Events: `on_client_map`, `on_client_unmap`, `on_focus_change` (`app_id`, `title`, `client_id`); `on_tag_change` reserved. Handlers: `list_clients`, `focused_client`, `find_client`, `spawn`, monitor queries (`list_monitors`, `monitor_info`, `monitor_modes`) and setters (`set_monitor_mode(name, width, height [, refresh_mhz])`, `set_monitor_position(name, x, y)`, `set_monitor_enabled(name, true)`, `set_monitor_scale(name, scale)`, `set_monitor_transform(name, 0..7)`), `view_tags` (bitmask), `set_mfact`, `set_nmaster`, `set_layout`, `add_keybind`, `list_keybinds`, `add_rule(app_id, title [, tags, floating, monitor])`, `list_rules`, `lock`, `unlock` (refused: always an error, no passwordless unlock over RPC), `reload_config`, `config_get`. These call `cmacs_dispatch_gowl_*` directly (locked, no Lisp).

## Events other cmacs subsystems emit (via `cmacs-podomation-emit-event`)

| Event | Emitted by |
|-------|-----------|
| `on_gsurf_navigate`, `on_gsurf_download`, `on_gsurf_permission`, `on_gsurf_crash` | gsurf browser buffers |
| `on_transcription_ready`, `on_keyword`, `on_speaker` | speech engine (`cmacs-speech.el`) |
| `on_voice_command` | voice commands that ran |
| `on_geofence_enter`, `on_geofence_exit` | gnuseye geofences (`fence`, `entity_id`, `kind`, `lat`, `lon`, ...) |
| `on_lql_watch` (`cmacs-lql-watch-event-name`) | LQL watches declared with `:event t` |
| `on_lql_prediction` (`cmacs-lql-prediction-event-name`) | predictive LQL watches |

They are emitted through the `cmacs` module, so bind them on a `cmacs->new()` pod. Emitters no-op when podomation is not compiled in or not running.

```text
pod c = cmacs->new();
c->on_lql_watch where event->watch == "dead-processes"
    => cmacs->notify("Processes exited", "{event->rows} now");

pod g = gowl->new();
g->on_focus_change => log->write_info("Focus: {event->app_id} - {event->title}");
```

```elisp
;;; -*- lexical-binding: t; -*-
;; Feed the LQL watch above.
(cmacs-lql-define-watch dead-processes
  "fetch processes | filter status == \"exit\" | fields name | sort name"
  :every 30 :key "name" :event t)

;; Fire a pod's rules now, as if its source had fired.
(cmacs-podomation-run-pod "standup" "on_tick" '(("why" . "manual")))
```

Shipped generator: `cmacs-secondbrain-ingest-podomation-install` writes an `inotify_event` rule that calls `cmacs-secondbrain-ingest-drop` over D-Bus for files dropped in `cmacs-secondbrain-ingest-drop-directory` (`C-u` shows the DSL instead).

## Plugin modules

Sources: timer, cron, inotify, dbus, journal, rss, healthcheck, ... Handlers: log, print, webhook, shell, transform, regex, ... Combined: http, gotify, ntfy, homeassistant, git, github/gitlab/forgejo, kubernetes, ssh, ai_chat, ai_claude_code, bacon, ... List the live set with `(cmacs-podomation-list-modules)` and `:describe <module>` in the REPL.

## Remote control

| Surface | Calls |
|---------|-------|
| MCP (registry, group `podomation`) | `podomation_control` (`action`: start/stop/status/run, `pod`, `event`), `podomation_list_pods`, `podomation_list_modules`, `podomation_stats`, `podomation_emit_event` (`event`, `data`), `podomation_set_context` (`context`), `podomation_load_file` (`file`), `podomation_reload` |
| MCP (C) | `podomation_eval_dsl` (`dsl`), `podomation_repl_eval` (`line`, persistent state) |
| emacsctl | `emacsctl pod emit|eval|load|modules|pods|reload|repl-eval|set-context|stats|status` |
| D-Bus | `org.cmacs.Editor1.Podomation` (incl. `RunPod(pod, event)`) |
| bacon | `pod start|stop|status|modules|pods|stats|eval|load|repl` |

Emit/set-context/load/reload are destructive and irreversible in the undo log (what a pod does is up to its author).

```json
{"name": "podomation_control", "arguments": {"action": "run", "pod": "standup"}}
{"name": "podomation_repl_eval", "arguments": {"line": "pod t = timer->new(5000);"}}
```

Agent rule: do not install long-lived rules or emit events into a user's engine without being asked; prefer `podomation_repl_eval` for iterative authoring and `:undef` what you created.

## Read more

- `doc_org/cmacs/podomation.org`
- `doc_org/cmacs/cmacs-lql-watch.org`
- `doc_org/cmacs/cmacs-voice-commands.org`
- `doc_org/cmacs/cmacs-gsurf.org`
- `doc_org/cmacs/cmacs-secondbrain.org`
