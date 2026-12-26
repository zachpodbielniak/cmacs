# Journal, redact, contexts

The privacy-shaped trio: the opt-in activity journal, the redaction policy it lends every model-facing surface, and named desktop arrangements built on the journal's checkpoint/restore machinery.

## Ground rules for an agent

- **You are a model-facing caller.** Every brigade tool call and everything over MCP, D-Bus, `emacsctl` and bacon (`inhibit-interaction` bound) is redacted. You will not see excluded windows/buffers/files, and you will not be told that anything was left out. Do not try to infer the rule set; never print it.
- **The journal is off by default and agents get no rows** unless the user sets `cmacs-journal-expose-to-agents`. Never turn it on, never flip that variable, never read the day files directly to get around it.
- **Restore and the daily note are human-only.** `cmacs-journal-restore`, `cmacs-journal-restore-execute`, `cmacs-journal-daily*` signal for an agent/RPC caller. There is no tool. Tell the user the `M-x` command instead.
- **Contexts: switch only via the `context_switch` tool**, which shows the person the plan and returns at once; it happens only if they confirm. Calling `cmacs-context-switch`/`cmacs-context-save` over `eval` is refused for remote callers.
- **Sensitive variables** (the filter rules, keys, anything named like a secret) answer one fixed sentence (`cmacs-redact-variable-refusal`). Treat that as final.

## Journal (`lisp/cmacs/cmacs-journal*.el`)

Spans (not samples) of the focused gowl window, selected buffer, gsurf URL, finished brigade runs. JSON Lines per day under `$XDG_STATE_HOME/cmacs/journal` (`cmacs-journal-directory`), 0700/0600. Text only: never screen contents, keystrokes, clipboard or buffer text.

| Command | Does |
|---|---|
| `cmacs-journal-mode` | Global minor mode: record. Off by default |
| `cmacs-journal-pause` / `cmacs-journal-resume` | Stop / start; a manual pause is never overridden |
| `cmacs-journal-flush` | Write queued spans now |
| `cmacs-journal-forget` | Delete a time range and/or regexp match (asks interactively) |
| `cmacs-journal-filters-reload` | Re-read rules (needed after changing `cmacs-journal-filters` in Elisp) |
| `cmacs-journal-filter-test` | What the filters make of the current event; `C-u` for a typed sample |
| `cmacs-journal-report` | Time by project/app/day/kind as an Org table |
| `cmacs-journal-at` / `cmacs-journal-reopen` | What was up around a moment / reopen its files and pages |
| `cmacs-journal-org-clock` | Insert CLOCK lines under the heading at point |

Key options: `cmacs-journal-retention-days`, `cmacs-journal-lql-days` (14, the LQL `activity` source window), `cmacs-journal-expose-to-agents` (nil).

### Filters (the one rule set)

A rule is `:match` (field→regexp alist, or a predicate) plus actions `:exclude`, `:drop`, `:replace`, `:hash`. Fields: `kind app title pid tags monitor buffer file mode project url detail`, plus `text` (free text, used only by redaction). Every rule matches the event *as it arrived*; nothing records which rule fired.

| Source | Use for |
|---|---|
| `cmacs-journal-default-filters` | Shipped: password managers, auth prompts, private windows, `.gpg`/`.authinfo`/`~/.ssh` |
| `cmacs-journal-filters` | Elisp, Emacs regexps; rules safe to publish in dotfiles |
| `cmacs-journal-filter-files` | YAML (default `~/.config/cmacs/journal-filters.yaml`), Perl-style regexps translated; rules that are themselves sensitive. Keep outside git/Stow |

**Fail closed:** a YAML file that exists but does not parse, or any unknown key/action/field/untranslatable regexp, means *no rule set*: the journal records nothing, redaction withholds everything, until fixed. A missing file is fine. YAML is read by the C primitive `cmacs-yaml-parse-file`.

```elisp
;;; -*- lexical-binding: t; -*-
(setq cmacs-journal-filters
      '((:match ((:app . "^org\\.keepassxc")) :exclude t)
        (:match ((:url . "bank")) :drop (:url :title))
        (:match ((:title . "Invoice"))
         :replace ((:title "[0-9]\\{6,\\}" "***"))
         :hash (:file))
        (:match ((:text . "sk-[A-Za-z0-9]\\{20,\\}"))
         :replace ((:text "sk-[A-Za-z0-9]\\{20,\\}" "[api key]")))))
(cmacs-journal-filters-reload)
(cmacs-journal-mode 1)
```

```yaml
# ~/.config/cmacs/journal-filters.yaml  (untracked, mode 0600)
filters:
  - match: {file: '/clients/'}
    exclude: true
  - match: {title: 'Invoice'}
    replace: [{field: title, regexp: '\d{6,}', with: '***'}]
```

### LQL `activity` source

Columns `time end duration kind app title buffer file mode project url monitor detail context tags`; `kind` is `focus`, `buffer`, `url`, `agent`, `idle`, `checkpoint`. Empty for agents unless exposed. Example (user's own REPL):

```
fetch activity | filter time > start_of_day(now()) and kind == "focus"
| summarize minutes = sum(duration) / 1m, by: app
| sort minutes DESC | limit 8
```

### Checkpoints, restore, daily note

| Command | Does |
|---|---|
| `cmacs-journal-checkpoint-mode` | Record arrangements every `cmacs-journal-checkpoint-interval` s (off by default) |
| `cmacs-journal-checkpoint-take` | Write one now |
| `cmacs-journal-restore` | Phrase ("an hour ago", "Tuesday 3pm", "before lunch") → plan buffer; nothing changes until confirmed |
| `cmacs-journal-restore-at-point` | Plan for the journal line at point (`R` / `C-c C-r`) |
| `cmacs-journal-daily` / `cmacs-journal-weekly` | Write the day's/week's Org note into PARA dailies (`cmacs-journal-daily-directory`) |
| `cmacs-journal-daily-preview` | Show the subtree, write nothing |
| `cmacs-journal-daily-mode` | Timer: yesterday's note, and today's at `cmacs-journal-daily-time` |

Pure Lisp API (safe to read, no side effects): `(cmacs-journal-restore-parse-time TEXT)` → seconds or nil; `(cmacs-journal-restore-plan TIME)` → plist. Applications are restarted, not resumed. Daily summary: `cmacs-journal-daily-summary` (nil), `cmacs-journal-daily-provider`/`-model` (local ollama), remote refused unless `cmacs-journal-daily-allow-remote`. The note owns only the `CMACS_JOURNAL_DAILY` subtree; spans are re-filtered under *today's* rules.

## Redact (`lisp/cmacs/cmacs-redact.el`)

`cmacs-redact-mode` is **on by default** and does not need the journal recording. Model-facing = `cmacs-redact-surfaces` (`tool`, `rpc`, `prompt`); decided by `cmacs-redact-active-p`, never by the caller. For the user's own commands every function is the identity.

| Function | Returns |
|---|---|
| `(cmacs-redact-window APP TITLE &optional PID)` | nil (excluded) or `(APP . TITLE)` possibly rewritten |
| `(cmacs-redact-buffer-p B)` / `(cmacs-redact-buffer B)` | excluded-p / nil or plist to print from |
| `(cmacs-redact-file-p F)` / `(cmacs-redact-url URL)` | excluded-p / nil or rewritten URL |
| `(cmacs-redact-text S)` | free-text rules applied; never nil |
| `(cmacs-redact-event PLIST)` | general form |
| `(cmacs-redact-capture-refused-p WHAT &optional TARGET)` / `cmacs-redact-capture-guard` | image capture gate (`desktop window client frame buffer gsurf video`…) |
| `(cmacs-redact-variable-p SYM)` / `cmacs-redact-sensitive-variable-p` | must-not-print check / registry alone |
| `(cmacs-redact-as-model BODY...)` | macro: BODY composes text a model will read |
| `(cmacs-redact-generation)` | cache-key component for redacted output |

Writing a new model-facing surface: `(require 'cmacs-redact)`, list only what passes, print rewritten values, never count or mention omissions, never put a rule in an error. Text composed later (timer/sentinel) outside a brigade tool must be wrapped in `cmacs-redact-as-model`.

```elisp
;;; -*- lexical-binding: t; -*-
(require 'cmacs-redact)
(defun my/visible-buffer-names-for-model ()
  "Names of visible buffers a model may see, rewritten per the rules."
  (cmacs-redact-as-model
    (delq nil (mapcar (lambda (w)
                        (let ((b (window-buffer w)))
                          (unless (cmacs-redact-buffer-p b)
                            (cmacs-redact-text (buffer-name b)))))
                      (window-list)))))
;; Add your own secret holders; leave the shipped default list alone.
(add-to-list 'cmacs-redact-sensitive-variables "\\`my-private-")
```

Check a rule: `M-x cmacs-redact-test` (`C-u` for a typed sample). Not covered: `eval`, `crispy_eval`, shells, `cmacs_c_*` (privileged), LQL engine sources (files/git/exec/SQL), brigade memory search.

## Contexts (`lisp/cmacs/cmacs-context*.el`)

A named arrangement (window tree, files, gsurf pages, gowl apps/tags/layouts). A switch only **adds and arranges**; it never closes a window or kills a buffer. Async; a second switch cancels the first. Saved as JSON under `cmacs-context-directory` (`$XDG_STATE_HOME/cmacs/contexts`), always through the journal filters (fail closed: nothing saved). Works without gowl (Emacs half only).

| Command | Does |
|---|---|
| `cmacs-context-save NAME` | Capture now; `C-u` picks categories from `cmacs-context-save-include` |
| `cmacs-context-switch NAME` | Switch; `C-u` shows the plan |
| `cmacs-context-update` / `cmacs-context-diff` | Save into current / show plan only |
| `cmacs-context-delete` / `cmacs-context-rename` | Saved state only; declarations remain |
| `cmacs-context-list` / `cmacs-context-menu` | Table / switcher (`Super+Ctrl+c`, `cmacs-context-key`) |
| `cmacs-context-cancel` / `cmacs-context-log` | Stop in-flight switch / step log |

Saved state beats the declaration per category; `cmacs-context-delete` returns to the declaration. YAML declarations via `cmacs-context-files` + `cmacs-context-reload-files`.

```elisp
;;; -*- lexical-binding: t; -*-
(cmacs-context-define "work"
  :directory "~/source/projects/cmacs"
  :files '("AGENTS.md")
  :apps '((:command "foot" :app "foot" :tag 2))
  :tags '(1)
  :layout "tile"
  :auto-save nil)            ; keep the declaration authoritative
(add-hook 'cmacs-context-after-switch-functions
          (lambda (new old) (message "context %s -> %s" old new)))
```

MCP (names reach you redacted; pass back the name as shown):

```json
{"name": "context_list", "arguments": {}}
{"name": "context_switch", "arguments": {"name": "work"}}
```

`context_switch` is destructive, so it is not on D-Bus or `emacsctl`; the read-only ones are (`emacsctl tool context list`).

`context_current` returns the current name or `none`. `context_switch` answers before the person has: check `context_current` later to see whether they agreed, and do not ask twice.

## Read more

- doc_org/cmacs/cmacs-journal.org
- doc_org/cmacs/cmacs-journal-restore.org
- doc_org/cmacs/cmacs-journal-daily.org
- doc_org/cmacs/cmacs-redact.org
- doc_org/cmacs/cmacs-context.org
