# libreclaw and clawtilla in cmacs

Chat with agents from org buffers (libreclaw) and drive a clawtilla agent fleet as a client (clawtilla). For the daemon itself (`clawtillad`, `clawtilla.yaml`, CLI, agent tools) use the separate `clawtilla` skill.

## Which one

| Need | Use | Gate |
|---|---|---|
| One agent per project, chat in an org buffer | libreclaw **embedded** (`cmacs-libreclaw-open`) | `--with-cmacs-libreclaw`, `IS-CMACS-LIBRECLAW` |
| Agent on another server that should drive *this* editor | libreclaw **remote** bridge (`cmacs-libreclaw-remote-connect`) | same |
| Many agents, teams, tasks, routines, computers | clawtilla **client** (`cmacs-clawtilla`) | `--with-cmacs-clawtilla` (needs glib + libreclaw), `IS-CMACS-CLAWTILLA`, `(cmacs-clawtilla-supported-p)` |

## libreclaw: embedded gateway

In-process `LcApp` on cmacs's GMainContext, sharing cmacs's podomation engine. Channels: matrix, email, webhook, local, and the `cmacs` channel (one room per project root). The `cmacs` channel declares reactions because cmacs registers a reaction callback: an agent's reaction is drawn as its own line (`AGENT reacted 👍` / `took back 👍`) by `cmacs-libreclaw--on-cmacs-reaction`, and `cmacs-libreclaw-message-hook` runs with `"cmacs" ROOM (:sender-name :reaction :added :message)` — it is never a message holding the emoji.

| Command / DEFUN | What |
|---|---|
| `cmacs-libreclaw-open` | One-shot: start (auto-generating config if needed), open `*libreclaw: <project>*` for the current project; history restored from disk |
| `cmacs-libreclaw-start` / `cmacs-libreclaw-stop` | Manual lifecycle; `start` does nothing if already running |
| `cmacs-libreclaw-running-p` | Check before starting |
| `cmacs-libreclaw-show-room` | Pick a `CHANNEL/ROOM-ID` buffer |
| `cmacs-libreclaw-send-message` | `(CHANNEL ROOM BODY &optional HTML-BODY THREAD-ID)` async send |
| `cmacs-libreclaw-list-channels`, `cmacs-libreclaw-list-rooms`, `cmacs-libreclaw-channel-connected-p`, `cmacs-libreclaw-cmacs-channel-connected-p` | Introspection; `cmacs-libreclaw-cmacs-channel-inject` signals `cmacs-libreclaw-error` while the channel is not connected, and a room keeps its compose text |
| `cmacs-libreclaw-reload-config`, `cmacs-libreclaw-config-validate`, `cmacs-libreclaw-config-preview` | Config |
| `cmacs-libreclaw-hatch` | Workspace wizard in an org buffer (`C-c C-c` answer, `C-c C-k` abort) |
| `cmacs-libreclaw-generate-default-config`, `cmacs-libreclaw-ensure-config` | Default YAML at `cmacs-libreclaw-default-workspace` |

Room buffer keys (`cmacs-libreclaw-room-mode`, org-derived; transcript above `* Compose` is sealed read-only):

| Key | Command |
|---|---|
| `C-c C-c` | `cmacs-libreclaw-send-compose` |
| `C-c C-k` | `cmacs-libreclaw-clear-compose` |
| `C-c C-x C-f` | `cmacs-libreclaw-attach-file` |
| `C-c C-a` | `cmacs-ai-view-attach` (paste visible buffers' text into compose) |

Key defcustoms: `cmacs-libreclaw-config-file`, `cmacs-libreclaw-auto-start`, `cmacs-libreclaw-default-workspace`, `cmacs-libreclaw-default-ai-provider` (`claude`/`openai`/`both` for the generated YAML only), `cmacs-libreclaw-default-prompt`, `cmacs-libreclaw-save-conversations-dir`, `cmacs-libreclaw-cmacs-channel-history-dir`.

**What the agent sees.** In cmacs's own agent rooms each send carries an invisible prelude listing on-screen buffers (no text); the room shows only what was typed. `cmacs-libreclaw-view-mode` is `tools` (agent fetches via MCP `get_buffer_content` / `current_view`) or `inline`; `cmacs-libreclaw-context-function` nil sends no prelude. Matrix/email/webhook rooms never get it — do not add screen context to them.

Podomation (module `cmacs_libreclaw`): action `send_message(channel: ..., room: ..., body: ...)` works, by name or position; `join_room`/`leave_room(channel: ..., room: ...)` join (id or `#alias`) and leave (id only) a Matrix room, as `cmacs-libreclaw-join-room`/`-leave-room` do from Lisp: they return once the homeserver is asked, the outcome goes to `cmacs-libreclaw-membership-functions` `(CHANNEL ROOM-ID JOIN ERROR)`, and the room is heard only until libreclaw stops unless it is in `channels.matrix.rooms`. Events, on a pod of the module (`pod lc = cmacs_libreclaw->new();`): `on_cm_lc_message` (`channel room thread sender_id sender body timestamp`), `on_cm_lc_response` (`channel room body`), `on_cm_lc_response_failed` (+ `error`), `on_cm_lc_channel_connected` / `_disconnected` (`channel`), `on_cm_lc_channel_error` (`channel error`), `on_cm_lc_session_created` / `_destroyed` (`session`). A rule's own sends fire no response event; there is no room joined/left event. Use the `podomation-dsl` skill for syntax.

## libreclaw: remote bridge

cmacs dials out over WebSocket to a libreclaw server's `/api/v1/bridge` and tunnels its own MCP surface to that server's agent. Bridge rooms appear as room buffers with channel id `"bridge"`.

| Command / DEFUN | What |
|---|---|
| `cmacs-libreclaw-remote-connect` | `(URL &optional TOKEN)`; bare host expands to `ws://HOST:7077/api/v1/bridge`; token from auth-source by host |
| `cmacs-libreclaw-remote-chat` | Shared `*libreclaw:bridge:local*` room |
| `cmacs-libreclaw-remote-open-room` | Any room id |
| `cmacs-libreclaw-remote-connected-p`, `cmacs-libreclaw-remote-status`, `cmacs-libreclaw-remote-disconnect` | State |

`cmacs-libreclaw-remote-mcp-servers` (default `(cmacs)`) is what gets exposed; only `cmacs` is honoured today. Connecting hands a remote agent your whole editor's MCP surface: only connect to a server the user named, and keep tokens in `~/.authinfo.gpg`, never in config or chat.

## clawtilla: fleet client

A client of a running `clawtillad` (unix socket locally, TCP remotely). It never embeds the daemon, so the fleet outlives the editor. There is no synchronous request: every call is async with a callback, because the main context is the editor's (and the compositor's under `--gowl`).

Connect and navigate:

| Command | What |
|---|---|
| `cmacs-clawtilla` | Resume the last daemon (`cmacs-clawtilla-resume-last`), else local; then the fleet |
| `cmacs-clawtilla-connect`, `-connect-local`, `-connect-profile`, `-connect-remote`, `-use-local`, `-disconnect` | Connections; profiles are clawtilla's own `~/.config/clawtilla/connections.yaml` |
| `cmacs-clawtilla-pair` | Trade a pairing code for a token, save a profile |
| `cmacs-clawtilla-start-daemon` / `-stop-daemon` | Only when the user asks; a fleet costs money and machines |
| `cmacs-clawtilla-menu` | Transient to everything; `cmacs-clawtilla-more-menu` for fleet-wide pages |
| `cmacs-clawtilla-open` | Follow a `clawtilla://` link or agent/room name |

Buffers (each: `?` transient, `gr` refresh, `TAB` fold / next page, `C-j`/`C-k` sections; Evil intercept maps, motion keys left alone):

| Buffer | Command | Notable keys |
|---|---|---|
| fleet `*clawtilla: NAME*` | `cmacs-clawtilla-fleet` | `RET` chat, `o` page, `s`/`S`/`R` start/stop/restart, `i` interrupt, `!` reset session, `D` remove, `P` linked fleets |
| conversation `*clawtilla: AGENT*` (a named session: `*clawtilla: AGENT · NAME*`) | `cmacs-clawtilla-chat`, `cmacs-clawtilla-chat-session-open` | `RET`/`i` compose buffer: `C-c C-c` send, `C-c C-k` abandon, `completion-at-point` (`M-TAB`) completes `@name` and `:shortcode` (`cmacs-clawtilla-chat-complete-emoji`; every `:shortcode:` expanded on send); `/help` lists 21 slash commands incl. `/session [new NAME\|switch\|rename NAME\|archive\|delete\|reset]`; `+`/`-` react / take back on the message at point (chips under a message are buttons); `Y` fork from the message at point; menu `?`: `w` switch session, `W` new, `R` rename, `A` archive, `X` delete |
| agent page | `cmacs-clawtilla-agent` | `RET` edit field, `A` account, `S` shared computer, `W`/`w` browser, `r`/`R`/`E` action rules |
| computer | `cmacs-clawtilla-computer` | `!` exec, `v`/`V` frame/screen, `o`/`O` watch, `u`/`U` take over/hand back (`i` typing refused until taken over); menu `w` opens remote-viewer (`computer.viewer` + `cmacs-clawtilla--vnc-viewer-launch`, password via a private file) |
| work | `cmacs-clawtilla-work` | Tasks, Decisions (`a` answer, `d` dismiss, `x` delete), Flow, Activity (`s` stop, `c` steer), Fleet, Grok (section menu `S` sets a bot up), Office |
| automation | `cmacs-clawtilla-automation` | `A` add routine (`C-u`: model, flags, `notify_result`, `max_start_failures`), `U` update field (incl. `notify_result`), `E` edit trigger; section menu `h` rehearses the routine/trigger at point (also a task on Work's Tasks), `g h` Rehearsals |
| one task | `cmacs-clawtilla-task` | `d` changes in `diff-mode` (`y` on a line there: Why?, `provenance.why`, answer in `*clawtilla why: PATH:LINE*`), `y` Why? by typed file+line, best-of: `A` Accept the pick, `C` choose, `x` reject all, `S` compare; `z` rehearse |
| rehearsals | `cmacs-clawtilla-rehearsals` (also `r` in `cmacs-clawtilla-more-menu`) | `RET` report (held calls in `cmacs-clawtilla-rehearsal-held`), `i` rehearse a brief (`cmacs-clawtilla-rehearse-form`; `H` in an agent's menu), `x` cancel, `D` remove |
| library / settings | `cmacs-clawtilla-library`, `cmacs-clawtilla-settings` | Skills, Memory; eight settings panels (connectors never show secrets); Matrix: `M` sign in, `mv` verify a device, `mx` cross-sign, `ms` status |
| alerts | `cmacs-clawtilla-alerts` | Daemon-owned read marks, shared by every client |
| others | `cmacs-clawtilla-board`, `-mail`, `-federation`, `-projects`, `-spending` (`o` group by, incl. `tag`: kind of work), `-devices`, `-teach` | |

0.83 commands (all `interactive`): sessions `cmacs-clawtilla-chat-session-switch`/`-new`/`-rename`/`-archive`/`-delete`/`-reset`, `cmacs-clawtilla-chat-sessions-list`, `cmacs-clawtilla-chat-fork`, `cmacs-clawtilla-chat-react`/`-unreact`; `cmacs-clawtilla-rehearsals-show`/`-cancel`/`-delete`, `cmacs-clawtilla-section-rehearse`, `cmacs-clawtilla-tasks-rehearse`; `cmacs-clawtilla-tasks-why`, `-tasks-diff-why`, best-of `cmacs-clawtilla-tasks-accept-pick`/`-choose-candidate`/`-reject-all`/`-compare` (all send `task.rank`); `cmacs-clawtilla-computer-vnc-viewer`. From Lisp: `cmacs-clawtilla-chat-session-open (CONN AGENT ROW)`, `cmacs-clawtilla-rehearse (PAYLOAD)` (exactly one source: `agent_id`+`brief`, `routine_id`, `trigger_id` or `task_id`). Faces: `cmacs-clawtilla-chat-reaction`, `-chat-reaction-mine`, `cmacs-clawtilla-rehearsal-held`.

Defcustoms: `cmacs-clawtilla-resume-last`, `cmacs-clawtilla-auto-reconnect`, `cmacs-clawtilla-request-timeout` (120 s, 0 = no limit; requests that wait for a person or a homeserver have longer limits of their own), `cmacs-clawtilla-display-buffer-function` (default takes over the window; set `pop-to-buffer` to split), `cmacs-clawtilla-fleet-no-team-first`, `cmacs-clawtilla-chat-fold-tool-runs`, `cmacs-clawtilla-chat-follow`, `cmacs-clawtilla-daemon-program`, hook `cmacs-clawtilla-connect-hook`.

Rules when driving it:
- Destructive verbs (`D` remove, `!` reset, Activity `s` which ends *every* turn of that agent, `X` stop idle, Decisions `x`) need the user's yes. A reset drops the session; a restart keeps it.
- Never reimplement a label, tally, tier or enum in Lisp — clawtilla's rule is that libclawt answers (ask it with `cmacs-clawtilla-ask`, e.g. `session-lineage`, `reactions`, `emoji-complete`, `rehearsal-report`, `diff-locate`, `why-text`; enums via `cmacs-clawtilla-enum`, e.g. `routine-notify`); `admin/cmacs-clawtilla-parity.sh` (`just clawtilla-parity`) fails on drift.
- Booleans to the daemon are JSON `t`/`:false`, never strings — a string is read as the default and silently succeeds.
- Rehearsals (`cmacs-clawtilla-rehearse PAYLOAD`) cost money: start one only when the user asks. Forking, deleting a session and reacting act as the operator — ask first.

### Since 0.83 (clawtilla 0.102)

| Command | What |
|---|---|
| `cmacs-clawtilla-view-toggle` (`V` in a conversation), `cmacs-clawtilla-view-off-everywhere` | Remote view: the agent of that conversation sees, or drives, this screen for a while |
| `cmacs-clawtilla-point` | Ask an agent about the window under the pointer; no key of its own |
| `cmacs-clawtilla-point-set` | `point.yaml`: deny list, picture size, `view_minutes`, endpoints |
| `cmacs-clawtilla-spend-chart` | Spend as bars: `p` period, `o` view, `a` agent (tag views only) |
| `cmacs-clawtilla-agent-confine-tools` | `computer.confine_tools`; offers the reset a running agent needs |
| `cmacs-clawtilla-settings-team-member-add` / `-remove` | `AGENT@ALIAS` of a linked fleet on a team |

- Turning remote view on, sending from Point and changing `point.yaml` are **human only**: refused in C under any RPC, hook, timer or agent. Do not look for another way in; ask the user to run the command.
- Remote view obeys the `deny` list of `point.yaml`, not cmacs's journal filters. Point and the line sent with a message obey both.
- `*clawtilla verify*` (emoji for a Matrix device verification) is answered by the person who can see the other device, never by an agent.
- An agent whose state is `external` cannot be started, stopped, reset or removed from here.

### Since 0.102 (clawtilla 0.110)

| Command | What |
|---|---|
| `cmacs-clawtilla-call` (`D` in a conversation), `cmacs-clawtilla-call-hang-up` (`X`) | Talk to an agent: this Emacs is the telephone; `*clawtilla call*` has the captions, `m` mute, `c` camera, `s` screen, `H` hang up |
| `cmacs-clawtilla-call-answer` / `-decline` | An agent that rings (`calls.may_call_me`) |
| `cmacs-clawtilla-call-read-along` | The transcript of a call held in another client |
| `cmacs-clawtilla-call-check` | Try the daemon's speech services (`calls.hear`, `calls.speak` must be set, else there are no calls) |
| `cmacs-clawtilla-decision-reveal` (`U` on a decision) | What an approval masks |

- Calling, answering, unmuting and showing the camera or the screen are **human only**, refused in C like remote view. Hanging up and muting are not. Never read `*clawtilla unmasked*`.
- Options: `cmacs-clawtilla-call-microphone`, `-speaker`, `-camera` (GStreamer descriptions, nil = the desktop's), `-echo-cancel`, `-gowl-toast`. Mode line: `☎MIC` / `☎muted`.
- `doc_org/cmacs/clawtilla-110.org`.

### The drawn office

`cmacs-clawtilla-office-view` draws the fleet in a libregnum view (needs `--with-cmacs-libregnum`; otherwise Work's Office page in words). Keys: `wasd`/arrows move, `q`/`e` turn, `f` fit, `m` 2D/3D, `z` zoom, `u` usage board, `o` find, `x` leave, click opens a conversation. Options: `cmacs-clawtilla-office-mode` (`"2d"`), `cmacs-clawtilla-office-fps`, `cmacs-clawtilla-office-slow-ms` (slow 3D falls back to 2D), `cmacs-clawtilla-office-adapter-directory` (nil: never load daemon-named native adapters — leave it nil unless the user sets it). It runs on the main thread, capped at 2/5 of it.

### LQL sources

`clawt_agents`, `clawt_tasks`, `clawt_usage`, `clawt_allowances`, `clawt_allowance_history`, `clawt_routines`, `clawt_incidents` — one row set across every connected fleet, each row with `fleet` and `as_of`. Read from an event-fed cache, never a live daemon call. Models see no rows unless `cmacs-clawtilla-lql-expose-to-agents` is non-nil (default nil); a query from an agent returns nothing otherwise — that is the privacy gate, not a bug. Tunables: `cmacs-clawtilla-lql-max-age`, `cmacs-clawtilla-lql-keep`, `cmacs-clawtilla-lql-history-file`.

## Examples

Open a project chat and send programmatically (embedded):

```elisp
;;; -*- lexical-binding: t; -*-
(unless (cmacs-libreclaw-running-p)
  (cmacs-libreclaw-start))
(cmacs-libreclaw-send-message "matrix" "!ops:example.com"
                              "Deploy finished on staging.")
```

Async request to the current fleet (the pattern every clawtilla buffer uses):

```elisp
;;; -*- lexical-binding: t; -*-
(let ((conn (cmacs-clawtilla-current)))
  (cmacs-clawtilla-request
   conn "msg.send"
   (list (cons 'target "scribe") (cons 'body "Summarize today's tasks.")
         (cons 'from "user"))
   (lambda (data err)
     (if err
         (message "clawtilla: %s" err)
       (message "sent; target state %s"
                (cmacs-clawtilla-get data 'target_state))))))
```

Fleet cost from an MCP client (rows only if the user enabled `cmacs-clawtilla-lql-expose-to-agents`):

```json
{"name": "lql_query",
 "arguments": {"query": "fetch clawt_usage | sort cost DESC | limit 5"}}
```

Remote bridge from the terminal (token comes from auth-source; run only when asked):

```bash
src/emacsctl eval '(cmacs-libreclaw-remote-connected-p)'
```

## Pitfalls

- Never edit a sealed transcript region (libreclaw or clawtilla); compose below `* Compose` or in the compose buffer.
- `cmacs-libreclaw-open` is idempotent and also opens the project room — prefer it to `cmacs-libreclaw-start`.
- `cmacs-clawtilla-request` raises `user-error` with the link notice when the connection is down; check `cmacs-clawtilla-connections` first.
- Under `--gowl` keep evals tiny; never loop over fleets from `emacsctl eval`.

## Read more

- doc_org/cmacs/libreclaw/index.org, overview.org, usage.org, configuration.org, remote.org, hatch.org, channels.org, dsl.org, api.org, troubleshooting.org
- doc_org/cmacs/clawtilla.org
- doc_org/cmacs/clawtilla-parity.org
- doc_org/cmacs/clawtilla-080.org
- doc_org/cmacs/clawtilla-083.org
- doc_org/cmacs/clawtilla-102.org
- doc_org/cmacs/clawtilla-federation.org
- doc_org/cmacs/clawtilla-office.org
- doc_org/cmacs/lql.org
- deps/clawtilla/docs/clients.org
