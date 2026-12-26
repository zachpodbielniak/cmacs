# office + dbexplorer — documents and databases as buffers

Read, edit and save `.docx/.xlsx/.pptx/.odt/.ods/.odp` without losing anything, and query/browse/edit SQLite, PostgreSQL and MySQL through orm-glib — from Elisp, brigade/MCP tools, D-Bus and `emacsctl`.

## office (`--with-cmacs-office`, default on)

Needs `libzip` + `libxml2` (Fedora: `libzip-devel`, `libxml2-devel`). LibreOffice is optional and never authoritative — only page preview and legacy formats; found on `PATH` or as a flatpak.

### The shadow-package invariant (protect it)

1. Saving an unedited document changes **zero bytes** — `cmacs-office-save` on a clean handle is a no-op.
2. Editing one part leaves every other part byte-identical (same bytes, CRC, compression). Unparsed features (SmartArt, macros, OLE, charts, signatures) survive untouched.

Consequences for agents: edit through the primitives/tools, never by unzipping and re-zipping; the ODF `mimetype` part is refused by `cmacs-office-set-part-bytes`/`cmacs-office-delete-part`; part names with `..`, absolute paths, backslashes or colons are rejected (attachments are untrusted); `cmacs-office-set-limits` bounds zip bombs.

### Reading

- `C-x C-f report.docx` opens an org **projection** (`cmacs-office-mode`) — the six extensions are claimed from `doc-view-mode`. Sheets become one org table each; decks one heading per slide. The projection is never what is saved.
- `cmacs-office-find-file` (PATH) → buffer. `cmacs-office-preview` shows laid-out pages via doc-view; `cmacs-office-preview-converter` resolves LibreOffice (native, then `cmacs-office-preview-flatpak-ids`). Flatpak entry point is `libreoffice`, not `soffice`.

### Handle API (integer handles; always close)

| Group | Functions |
|---|---|
| Lifecycle | `cmacs-office-supported-p`, `cmacs-office-open` → handle, `cmacs-office-close`, `cmacs-office-path` |
| Identity | `cmacs-office-format` (`docx`… from contents, not extension), `cmacs-office-kind` (`text`/`sheet`/`slides` — branch on this), `cmacs-office-family` (`ooxml`/`odf`), `cmacs-office-main-part`, `cmacs-office-metadata`, `cmacs-office-known-formats` |
| Content | `cmacs-office-text`, `cmacs-office-blocks` (plists with `:index :id :level :slide :text`), `cmacs-office-cells`, `cmacs-office-sheet-names` |
| Edit (queued) | `cmacs-office-set-cell` (H SHEET ROW COL &optional TEXT FORMULA; 1-based; formula without `=`), `cmacs-office-set-block` (H ID INDEX TEXT), `cmacs-office-set-slide-text` (H SLIDE INDEX TEXT) |
| Raw parts | `cmacs-office-part-names`, `cmacs-office-part-bytes`, `cmacs-office-set-part-bytes`, `cmacs-office-delete-part`, `cmacs-office-relationships`, `cmacs-office-content-type` |
| Save | `cmacs-office-dirty-p`, `cmacs-office-revert`, `cmacs-office-save`, `cmacs-office-save-as` |
| Formulas | `cmacs-office-formula-eval` (FORMULA CELLS &optional SHEET; nil = unsupported, keep cached value), `cmacs-office-formula-normalise` |
| Authoring | `cmacs-office-author` (OUTPUT &optional BUFFER): org → `.docx` (native, styles from `cmacs-office-author-template`) or `.odt` (ox-odt). No xlsx/pptx authoring by design. |

Fidelity: setting a paragraph changes only the words that differ; other words keep their formatting, and pictures, notes, comments, bookmarks and fields stay in place (a slide shape is reworded as a whole in its first run's formatting). Setting an `.ods` cell keeps its comment and pictures. An edited `.xlsx` with formulas is marked `fullCalcOnLoad`; dependents show old values until a spreadsheet program opens it. `C-x C-s` asks before overwriting a file that changed on disk; `cmacs-office-save` does not. A cell covered by a merge is refused (OpenDocument and `.xlsx`) (set the cell the merge starts at). Overwriting the first cell of a shared `.xlsx` formula keeps the other cells' formulas. Tables, charts and pictures on a slide are read-only.

```elisp
;;; -*- lexical-binding: t; -*-
;; List Q3's numeric cells, set Q3!C2 and save, touching only the sheet part.
(let ((h (cmacs-office-open "~/Documents/budget.xlsx")))
  (unwind-protect
      (progn
        (dolist (c (cmacs-office-cells h))
          (when (and (equal (plist-get c :sheet) "Q3")
                     (string-match-p "\\`[0-9.]+\\'" (plist-get c :text)))
            (message "%s = %s" (plist-get c :ref) (plist-get c :text))))
        (cmacs-office-set-cell h "Q3" 2 3 "1250")
        (when (cmacs-office-dirty-p h)
          (cmacs-office-save h)))
    (cmacs-office-close h)))
```

### Agent tools (brigade registry → MCP, CLI agents, AI menu)

| Tool | Args | Notes |
|---|---|---|
| `office_info` | path | cheap; format, kind, sheets/slides, properties — call first |
| `office_read` | path | whole text, capped |
| `office_outline` | path | INDEX, level/slide, text — the anchors for editing |
| `office_cells` | path, [sheet] | `Sheet!REF<TAB>VALUE  [=formula]` |
| `office_set_cell` | path, ref (`Sheet1!B7`), value (leading `=` = formula) | destructive, asks, irreversible, saves |
| `office_set_text` | path, index, text, [slide] | destructive, asks, irreversible, saves |

```json
{"tool": "office_outline", "arguments": {"path": "/home/user/Documents/report.docx"}}
{"tool": "office_set_text", "arguments": {"path": "/home/user/Documents/report.docx", "index": 4, "text": "Revenue rose 12% in Q4."}}
{"tool": "office_set_cell", "arguments": {"path": "/home/user/Documents/budget.xlsx", "ref": "Q3!C2", "value": "=SUM(C3:C9)"}}
```

Workflow: `office_info` → `office_outline`/`office_cells` → one `office_set_*` per change (each is a separate approval and a save; there is no undo).

## dbexplorer (`--with-cmacs-dbexplorer`, default on)

Backends resolve by URL scheme through orm-glib (sqlite, postgresql, mysql). Buffers: connections list, schema tree, SQL editor (derived from `sql-mode`), results grid.

### Connections and secrets

- `cmacs-dbexplorer-connections`: alist of NAME → plist (`:url`, `:read-only`, `:inline-password`). URLs carry **no password**; it is looked up through `auth-source` by host/user/port at connect time. `:inline-password t` is an explicit opt-out for throwaway DBs.
- `:read-only t` is a flag on the **C-side connection**: only `SELECT`, `VALUES`, `SHOW`, `EXPLAIN` of a read, `WITH … SELECT` without DML CTEs and read-only pragmas pass; multi-statement strings are refused; everything else signals `cmacs-dbexplorer-error`. Every path (grid, M-x, brigade, MCP, D-Bus, emacsctl) inherits it. Mark production read-only.
- Extra connection providers: `cmacs-dbexplorer-register-connection-source` (`:enumerate`).

```elisp
;;; -*- lexical-binding: t; -*-
(setq cmacs-dbexplorer-connections
      '(("notes" :url "sqlite:////home/user/Documents/notes/.org-roam.db" :read-only t)
        ("appdb" :url "postgresql://user@localhost:5432/appdb")))
;; ~/.authinfo.gpg:  machine localhost port 5432 login user password ...
(cmacs-dbexplorer-query "notes" "SELECT title FROM nodes LIMIT 20"
                        :on-result (lambda (result) (message "%S" result))
                        :on-error  (lambda (msg) (message "db error: %s" msg)))
```

### Commands and UI

- `M-x cmacs-dbexplorer` = workbench layout; pieces: `cmacs-dbexplorer-connections`, `cmacs-dbexplorer-schema`, `cmacs-dbexplorer-sql`. `cmacs-dbexplorer-connect` / `cmacs-dbexplorer-connect-url` (URL &optional NAME READ-ONLY). `cmacs-dbexplorer-send-region` runs a region from any `sql-mode` buffer.
- Schema tree is lazy (`TAB` open, `RET` browse, `c`/`I`/`F` columns/indexes/FKs, `s` SQL editor); auto-opens one default schema (`cmacs-dbexplorer-schema-default-names`, toggle `cmacs-dbexplorer-schema-auto-expand`).
- Grid: pages of `cmacs-dbexplorer-page-size` (500), `]`/`[` page, `o` server-side sort, `f` WHERE fragment (UI only, never agents), `K` cancel, `E` export, `RET` full cell; wide values truncated at `cmacs-dbexplorer-column-max-width`.
- SQL editor: `C-c C-c` run statement/region, `C-c C-b` buffer, `C-c C-e` EXPLAIN, `C-c C-k` cancel/close, `C-c C-h` history, `C-c C-w` switch connection.

### Editing is staged

- `e` edit cell (`C-u e` = NULL), `i` insert, `D` delete, `u`/`U` unstage, `C-c C-c` review the **parameterized SQL** then `c` commits all in one transaction. `R` toggles immediate mode per buffer (header shows `[IMMEDIATE WRITES]`); default from `cmacs-dbexplorer-edit-mode`.
- Rows need the full primary key in the result; each UPDATE/DELETE expects exactly 1 affected row or the whole batch rolls back. `cmacs-dbexplorer-allow-editing-without-pk` relaxes this behind a per-commit confirm — leave it off.

### Export

Grid `E` transient: `x` writes the page on screen (Lisp), `S` re-runs through C and streams everything (CSV/JSON from orm-glib; org table in Elisp). Exports are classified as reads. New formats: `cmacs-dbexplorer-register-exporter`.

### Remote surfaces

| MCP tool | D-Bus `org.cmacs.Editor1.DbExplorer` | `emacsctl` |
|---|---|---|
| `db_connections` | `Connections` | `db connections` |
| `db_connect` / `db_disconnect` | `Connect` / `Disconnect` | `db connect NAME` / `db disconnect NAME` |
| `db_query` (connection, sql, [max_rows]) | `Query`, `QueryLimited` | `db query NAME SQL [MAX_ROWS]` |
| `db_tables` (connection, [schema]) | `Tables` | `db tables NAME` |
| `db_columns` (connection, table, [schema]) | `Columns` | `db columns NAME TABLE` |
| `db_execute` (connection, sql) | `Execute` | `db execute` |
| `db_export` (connection, sql, format csv/json, path) | `Export` | `db export` |

Rules: connections are addressed by **saved name only**, never URL (no caller can invent credentials). `db_query` is always classified as a read and capped (rows + chars). `db_query` and `db_export` are read-only on every connection, enforced by the database itself (SQLite `query_only`, a `READ ONLY` transaction elsewhere), and a statement that cannot be classified is refused; from Lisp pass `:read-only t` to `cmacs-dbexplorer--query-async` / `--export-async`. `db_execute` and `db_export` are destructive and go through brigade approval; a read-only connection refuses `db_execute` in C regardless. Timeouts: `cmacs-dbexplorer-tools-timeout` (30 s), `cmacs-dbexplorer-tools-export-timeout` (600 s; cancelled on timeout).

```json
{"tool": "db_tables", "arguments": {"connection": "notes"}}
{"tool": "db_query", "arguments": {"connection": "notes", "sql": "SELECT id, title FROM nodes ORDER BY title LIMIT 50", "max_rows": 50}}
```

```bash
src/emacsctl db connections
src/emacsctl db columns appdb users
src/emacsctl db query appdb "SELECT count(*) FROM orders WHERE created_at > now() - interval '1 day'"
```

### Extending

`cmacs-dbexplorer-model.el` owns state; views never talk to each other. Registries: `cmacs-dbexplorer-register-view`, `-register-result-action` (`:key :label :run`), `-register-exporter`, `-register-connection-source`. Hooks: `cmacs-dbexplorer-connection-state-functions`, `-result-received-functions`, `-schema-updated-functions`, `-edits-applied-functions` (a signalling handler is reported and skipped).

## Agent rules

- Prefer `office_info`/`db_connections` first; they are cheap and tell you what exists.
- Never bypass the office handle API with zip tools, and never write to a DB through `db_execute` when the user asked a question — use `db_query`.
- Never put passwords in `cmacs-dbexplorer-connections`; tell the user to add an authinfo line.

## Read more

- doc_org/cmacs/cmacs-office.org
- doc_org/cmacs/office/index.org, doc_org/cmacs/office/reference.org, doc_org/cmacs/office/fidelity.org, doc_org/cmacs/office/architecture.org, doc_org/cmacs/office/formats.org
- doc_org/cmacs/cmacs-dbexplorer.org
- lisp/cmacs/cmacs-office-tools.el, lisp/cmacs/cmacs-dbexplorer-tools.el, lisp/cmacs/cmacs-dbexplorer-model.el
