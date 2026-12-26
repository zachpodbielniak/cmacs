# Second brain: PARA, roamgraph, secondbrain, ingest

How cmacs models the PARA notes tree, visualises it (roamgraph, secondbrain ARMS rings), and files new material into it (ingest, migrate, memory re-index).

## Ground rules for an agent

- **Notes are Org, never Markdown.** Every ingested note is an org-roam node (`:ID:`, header keywords, `00_index.org` bullet). Do not hand-write `.md` into the tree.
- **Prefer the ingest tools over writing files.** `secondbrain_ingest` places, summarises, links related notes by real `:ID:` and re-indexes memory; a hand-written file does none of that.
- **Ingest and migrate are `:destructive`.** `secondbrain_migrate` also `:confirm 'ask`. Use `dry_run` / plan mode first and show the user the plan.
- **Everything is async.** `secondbrain_ingest` returns queued job ids; poll `secondbrain_ingest_status`. Never block the main thread waiting (under `--gowl` it is the desktop).
- **Visualiser tools open a libregnum buffer** on the user's screen. Only open one when asked.

## PARA (`lisp/cmacs/cmacs-para.el`)

The single answer to "which bucket is this file in?", shared by roamgraph colouring, secondbrain's Memory ring and the LQL `notes` sources.

| Dir | Meaning | Colour |
|---|---|---|
| `00_inbox/` | unprocessed captures | amber |
| `01_projects/` | time-bounded work | blue |
| `02_areas/` (`dailies` split out) | ongoing responsibilities | green (dailies violet) |
| `03_resources/` | topic reference | yellow |
| `04_archives/` | inactive, original path preserved | grey |

`cmacs-para-roots` is a list; the longest matching root wins. Paths outside every root classify as nil.

```elisp
;;; -*- lexical-binding: t; -*-
(cmacs-para-classify "~/Documents/notes/01_projects/work/x.org")
;; => (:category projects :dir "01_projects" :scope work
;;     :special nil :bucket "01_projects" :rel "01_projects/work/x.org")
(cmacs-para-bucket file)     ; grouping string a colour keys on
(cmacs-para-color bucket)    ; 0xRRGGBBAA
(cmacs-para-root-for file)   ; which root holds it
(cmacs-para-relative file)   ; path relative to that root
```

## roamgraph (`cmacs-roamgraph*.el`, `cmacs/roamgraph/`)

In-editor org-roam-ui replacement; needs `--with-cmacs-roamgraph` (+ libregnum, glib), default on. Renders under pgtk and `--lrg`.

| Command | Does |
|---|---|
| `cmacs-roamgraph` / `cmacs-roamgraph-3d` | Whole graph, flat / 3D |
| `cmacs-roamgraph-here` | Centred on the node at point (daily driver) |
| `cmacs-roamgraph-local` | N-hop neighbourhood (prefix arg = N) |
| `cmacs-roamgraph-jump` | Jump by name |
| `cmacs-roamgraph-refresh` | Re-read and rebuild |
| `cmacs-roamgraph-similarity-edges` | Add violet `sim` edges from the brigade index |

Keys in the view: `h j k l` spatial; `]` / `[` descend / ascend (breadcrumb); `>` `<` peers; `o` pick a link; `/` incremental search; `g /` jump by name; `RET` open at the heading; `O` other window; `y` copy `[[id:]]`; `g r` re-root, `u` undo; `t` tag filter, `c` clear, `z` orphans, `C` colour scheme (`para degree tag recency`); `D` dashboard panes, `e` nodes, `i` inspector, `T` tags, `W` close panes.

Data: `cmacs-roamgraph-source` (`auto`) reads `cmacs-roamgraph-db-location` via builtin SQLite, no org-roam package needed. Only `id` links become edges (`cmacs-roamgraph-include-cite-links` adds cites). Values are emacsql-`prin1`'d: unwrap with `cmacs-roamgraph-db--unwrap`. Orphans hidden by default (`cmacs-roamgraph-show-orphans`). Look: `cmacs-roamgraph-background` (`nebula`; nil = plain), `cmacs-roamgraph-starfield`, `cmacs-roamgraph-bloom` (0.8, 0 = off; `cmacs-secondbrain-bloom` for the other map), `cmacs-roamgraph-label-size` (15, scales with the view); node area and the light inside a node go by link count. Extend the inspector with `cmacs-roamgraph-register-inspector-action`.

## secondbrain ARMS (`cmacs-secondbrain*.el`, `cmacs/secondbrain/`)

Your agentic workspace as four rings around a centre: **Skills** (inner) → **Memory** (PARA notes, largest) → **Routines** → **Applications** (outer; standing trust). Sibling of roamgraph via `cmacs/graphcore/`; either builds alone.

| Command / option | Does |
|---|---|
| `cmacs-secondbrain` / `cmacs-secondbrain-3d` | Open flat / free camera |
| `cmacs-secondbrain-start-collapsed` | t: open to department hubs (`TAB` one, `e` all, `c` collapse) |
| `/` / `M-/` / `~` | Substring / semantic search / similar to selection (`n` `N` walk matches, expanding departments); `?` menu |
| `cmacs-secondbrain-add-similarity-edges` | Third search tier |
| `x` / `F r` / `F t` / `t a` | Isolate / ring filter / tag palette / age fade (`cmacs-secondbrain-age-fade-days`) |
| `i` / `p` / `W` | Inspector / preview / close panes |
| `I` | Ingest from the view |
| `cmacs-secondbrain-enabled-sources` | Which sources contribute |
| `cmacs-secondbrain-organic` / `-link-bundling` / `-view-angle` | Loose rings 0..1 (0 = lattice) / long links bend to the centre 0..1 / `(AZIMUTH . ELEVATION)` the 3D view is framed from |

A failing source costs one ring member, not the map. Add members by registration, never by patching:

```elisp
;;; -*- lexical-binding: t; -*-
(cmacs-secondbrain-register-source
 :name 'my-crm :ring 'applications :label "CRM"
 :enumerate (lambda ()
              (list (list :id "crm" :title "Work CRM" :kind 'app))))
(cmacs-secondbrain-register-inspector-action
 "R" "run it" (lambda (id) (message "would run %s" id)))
```

## Ingest (`cmacs-secondbrain-ingest*.el`)

Anything (file, dir, URL, YouTube, audio/video via whisper, PDF/EPUB, office docs, mail, CSV/JSON, text, `--crawl`) → one Org roam node with summary, content, `* See also` (related by brigade memory, only real `:ID:`s), and an index bullet.

**Placement precedence:** `:directory` (exact) → `:para` + `:category` (created with its own `00_index.org` if `cmacs-secondbrain-ingest-create-directories`) → model against the real tree when `cmacs-secondbrain-ingest-placement` is `detect` (validated; below `cmacs-secondbrain-ingest-placement-min-confidence` ignored) → `00_inbox`. Category without sub path → `cmacs-secondbrain-ingest-default-scope` (`personal/`). Default model `claude-code`/`sonnet`; `no_ai` still writes the note.

| Surface | Form |
|---|---|
| Interactive | `cmacs-secondbrain-ingest`, `-region`, `-buffer`, `-clipboard`, `-dired`, `-record`; queue `cmacs-secondbrain-ingest-queue` (`!` doctor) |
| Elisp | `(cmacs-secondbrain-ingest-run INPUTS &rest OPTS)`, `cmacs-secondbrain-ingest-wait` |
| CLI | `emacsctl sb ingest [-p PARA] [--category SUB] [-T TYPE] [-N] [--dry-run] [-w] URL\|FILE\|-`; `sb jobs`, `sb status ID`, `sb cancel ID`, `sb tree`, `sb find`, `sb doctor`, `sb migrate`, `sb watch true` (aliases `second-brain`, `secondbrain`) |
| D-Bus | `org.cmacs.Editor1.SecondBrain` |
| Chat | `/ingest URL`, `/ingest -p resources -c technical/linux URL`, `/ingest -- text`, `/ingest` or `C-c C-b` files the chat into `cmacs-ai-ingest-chat-directory` |
| Drop folder | `cmacs-secondbrain-ingest-drop-directory` (`~/Documents/inbox`) watched by `cmacs-secondbrain-ingest-watch-mode` or `cmacs-secondbrain-ingest-podomation-install`; both end in `cmacs-secondbrain-ingest-drop` (the rule passes the folder, never a file name); with `cmacs-secondbrain-ingest-drop-after` `keep` a file is read again only when it changes; options `cmacs-secondbrain-ingest-drop-options` |

`--sanitize` redacts before the model sees material (`cmacs-secondbrain-ingest-redaction-rules`; number-shaped rules off by default).

Hooks: `cmacs-secondbrain-ingest-after-note-functions` (plist `:file :id :title :kind :source :dir :tags :summary :related`), `cmacs-secondbrain-ingest-after-job-functions`.

```elisp
;;; -*- lexical-binding: t; -*-
(add-hook 'cmacs-secondbrain-ingest-after-note-functions
          (lambda (info)
            (message "filed %s in %s"
                     (plist-get info :title) (plist-get info :dir))))
(cmacs-secondbrain-ingest-run '("https://example.org/wayland-notes")
                              :para "resources" :category "technical/linux")
```

```sh
emacsctl sb ingest -p resources --category technical/linux -w https://example.org/a
emacsctl tool secondbrain find --query "wayland protocols"
```

## MCP tools (15)

| Tool | Key args |
|---|---|
| `secondbrain_ingest` | `input` or `text`, `para`, `category`, `directory`, `tags`, `type`, `prompt`, `no_ai`, `no_summary`, `sanitize`, `crawl`, `depth`, `max_pages`, `link`, `dry_run` |
| `secondbrain_ingest_status` / `secondbrain_ingest_cancel` | `id` (e.g. `sbi-3`; omit for all) |
| `secondbrain_tree` | `para`, `category`, `files` — read before choosing a place |
| `secondbrain_find` | `query`, `limit` — search notes (brigade memory) |
| `secondbrain_doctor` | what this host can read |
| `secondbrain_migrate` | `dir`, `apply`, `ai`, `remove` (`trash`); plans unless `apply` |
| `secondbrain_open`, `_set_layout`, `_search` (`query`, `semantic`), `_expand`, `_node_info`, `_stats`, `_sources`, `_refresh` | drive the visualiser |

Typical agent flow: tree → ingest with `dry_run` → ingest → poll status.

```json
{"name": "secondbrain_tree", "arguments": {"para": "resources"}}
{"name": "secondbrain_ingest",
 "arguments": {"input": "https://example.org/paper.pdf",
               "para": "resources", "category": "technical/linux",
               "tags": "wayland,graphics", "dry_run": true}}
{"name": "secondbrain_ingest_status", "arguments": {"id": "sbi-3"}}
```

## Migrate Markdown → Org

`cmacs-secondbrain-ingest-migrate` / `emacsctl sb migrate [DIR] [--apply]` / `secondbrain_migrate`. In place, exact same base name, links rewritten to `[[id:]]` (ids minted up front, only for notes that will be written; an existing Org note without one is linked by file). Front matter: title, description, tags, created, aliases go to the header; other simple keys become a list under `Front matter`, structured ones a YAML block there. Plans by default; archives skipped; originals kept unless `remove` = `trash`.

## Memory index stays current

After each note, `cmacs-brigade-memory-update-files` re-indexes just that note and its index (seconds, not a rebuild), so the next `find` / related-notes step sees it. Disabled by `cmacs-secondbrain-ingest-reindex-memory` nil; skipped until a first `cmacs-brigade-memory-build`. Memory roots: `cmacs-brigade-memory-roots`.

## Read more

- doc_org/cmacs/cmacs-para.org
- doc_org/cmacs/cmacs-roamgraph.org
- doc_org/cmacs/roamgraph/README.org, doc_org/cmacs/roamgraph/reference.org, doc_org/cmacs/roamgraph/extending.org
- doc_org/cmacs/cmacs-secondbrain.org
- doc_org/cmacs/secondbrain/README.org, doc_org/cmacs/secondbrain/reference.org, doc_org/cmacs/secondbrain/extending.org
- doc_org/cmacs/graphcore.org
