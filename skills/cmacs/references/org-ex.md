# org-ex: live widgets and ink in Org buffers

Summarises `doc_org/cmacs/org-ex/org-ex.org` (worked files in `doc_org/cmacs/org-ex/examples/`). Feature `org-ex` (`IS-CMACS-ORG-EX`), on by default. Three layers:

- `cmacs/org-ex/lib/` is liborgex. It holds the GObject types `OrgExDocument`, `OrgExWidget`, `OrgExBinding`, `OrgExChannel` and the ink strokes.
- `cmacs/org-ex/cmacs-org-ex.c` holds the `org-ex-*` DEFUNs. `cmacs-org-ex-ink-capture.c` is the GTK3 drawing window.
- `lisp/cmacs/cmacs-org-ex*.el` handles the mode, scanning, binding, export, state and the JS bridge. `lisp/cmacs/cmacs-ink*.el` handles ink modes, marginalia, region ink and storage.

GTK widgets are real `GtkWidget`s placed in the frame by the cmacs `gtk-embed` xwidget. That only works under **pgtk** (GTK3, not GTK4), not `--lrg` or a tty.

## Turning it on

- Put `#+ORGEX: t` in the file header to have `org-mode-hook` enable `cmacs-org-ex-mode` on open. Otherwise use `M-x cmacs-org-ex-mode` (lighter ` OrgEx`).
- The mode makes an `OrgExDocument` and restores sidecar state. It runs the `#+ATTR_ORGEX: :eval t` emacs-lisp src blocks first, so they can register bridge handlers, then instantiates every `#+BEGIN_WIDGET`.
- It rescans on `after-change-functions`. When the buffer is killed or the mode is turned off, it saves state and tears everything down.
- Defaults: `cmacs-org-ex-default-width` 400 and `cmacs-org-ex-default-height` 200. Faces: `cmacs-org-ex-widget-border`, `-header`, `-output`.

## Evaluation policy (safety)

Opening a `#+ORGEX: t` file can run code in it. That file may have come from mail, a clone or the second-brain ingester.

- `cmacs-org-ex-eval-policy` is `ask` (the default; asks once per buffer), `always` or `never`. `cmacs-org-ex-eval-trusted-directories` lists trees that skip the prompt.
- The policy gates everything that runs: `#+ATTR_ORGEX: :eval t` src blocks (only `t` or `yes` runs) and `elisp`, `crispy` (C), `bacon` (shell) and `wayland` (spawns `:command`) widgets. A refused widget shows the policy error in its place; reactive and `:interval` rebuilds are refused too.
- `slider`, `web`, `buffer` and `image` need no permission. A `web` widget still loads its `:url`.
- When no prompt can be shown (batch, or an RPC with `inhibit-interaction`), the answer is no. `M-x cmacs-org-ex-allow-eval` allows the buffer and rescans.
- An agent never sets the policy to `always`, never adds a trusted directory for the user, and never opens an untrusted `#+ORGEX: t` file with `find_file`. Read it with `get_buffer_content` on a buffer where the mode is off, or read the file directly.

## Widget blocks

```org
#+ORGEX: t
#+PROPERTY: brightness 128
#+BEGIN_WIDGET slider
:min 0
:max 255
:value 128
:bind brightness
:width 50%
:height 60
#+END_WIDGET
```

A widget's ID is `<subtype>-<buffer offset of BEGIN_WIDGET>`. It keys registration, state and export.

| Subtype | Properties | Notes |
|---|---|---|
| `slider` | `:min` 0, `:max` 100, `:value` 50, `:step` 1 | `GtkScale` via GI |
| `web` | `:url` or `:html`, `:bridge t` | WebKit2GTK 4.1 view |
| `buffer` | `:file` (required), `:editable t` | path relative to the Org file |
| `elisp` | `:code` | result: a GObject (wrapped) or any value shown as HTML |
| `crispy` | `:code` | C; shows the code and its stdout |
| `bacon` | `:code` | shell; shows the code and its output |
| `wayland` | `:command` (required), `:args` | needs a running gowl (`--gowl`); embedded like `gowl-embed-into` |
| `image` | `:file` (required), `:scale` 1.0 | GdkPixbuf formats; shown at its own size, capped to the window, unless `:width`/`:height` are given |

Properties every widget takes:

- `:width` takes pixels or `N%` of the window body (recomputed on resize). `:height` takes pixels or `auto` (only `image` and `web` support `auto`).
- `:bind PROP` links the widget to a `#+PROPERTY: PROP` line. `:direction` is `both` (default), `to-widget` or `from-widget`.
- `:publish CH` and `:subscribe CH` connect widgets to named channels, which are created lazily per buffer.
- `:reactive t` rebuilds the widget when its `:subscribe` channel fires. `:interval N` rebuilds it every N seconds on a timer. If a rebuild fails the old widget stays.
- Inline form: `[[widget:slider:min=0,max=100][Temp]]` is an Org link. It exports as a `<span class="org-ex-widget">` in HTML and as text elsewhere.

## Channels, bindings and the JS bridge from Lisp

```elisp
(let ((ch (org-ex-channel-create "data-feed")))
  (gobject-connect ch "message" (lambda (v) (message "got %s" v)))
  (org-ex-channel-publish ch "42"))
```

The JS bridge only works on `web` widgets with `:bridge t`. Register handlers before the widgets exist, for example in a `#+ATTR_ORGEX: :eval t` block:

```elisp
(require 'cmacs-org-ex-bridge)
(cmacs-org-ex-bridge-register "greet" (lambda (data) (message "Hello, %s" data)))
```

The page sends `window.webkit.messageHandlers.cmacs.postMessage(JSON.stringify({action: "greet", data: "world"}))`.

- The handler gets the `data` string. Nothing is returned to JS (there is no callback).
- To push a value back, publish on a channel the `web` widget subscribes to.
- `cmacs-org-ex-bridge-unregister` removes a handler.

## Custom widget types

```elisp
(cmacs-org-ex-register-widget-type "my-gauge"
  (lambda (props width height)          ; PROPS: alist of ("key" . "value") strings
    (let ((w (org-ex-widget-gtk-new
              (gi-call "Gtk" "label_new" (or (cdr (assoc "label" props)) "Gauge")))))
      (org-ex-widget-set-size w width height)
      w)))
```

- Query the registry with `cmacs-org-ex-widget-types` and `cmacs-org-ex-widget-type-p`.
- For full control, subclass `OrgExWidget` in C (vfuncs `render`/`update`/`teardown`/`save_state`/`restore_state`) and implement `OrgExExportable`.

Primitive DEFUNs:

- Document: `org-ex-document-create`, `-register-widget`, `-get-widget`, `-remove-widget`, `-teardown-all`, `-notify-property-changed`.
- Widgets: `org-ex-widget-gtk-new`, `-web-new URL W H`, `-web-new-from-html`, `-buffer-new FILE &optional EDITABLE`, `-code-new LANG CODE`, `-code-set-result`, `-set-size`, `-teardown`, `-gtk-get-widget`.
- Binding, channels and export: `org-ex-binding-create`, `org-ex-channel-create`/`-publish`, `org-ex-widget-export-html`/`-text`.

## State and export

- **State:** widget values persist to the sidecar `FILE.org.org-ex-state`, a `prin1` alist. They are saved at teardown and restored 100 ms after the mode starts.
  - Knobs: `cmacs-org-ex-state-enabled` and `cmacs-org-ex-state-suffix`.
  - `M-x cmacs-org-ex-state-delete` removes the sidecar.
- **Export:** these are on the `C-c C-e w` menu.
  - `h`/`H` run `cmacs-org-ex-export-to-html`/`-as-html` (backend `org-ex-html`). A live widget exports its HTML, a GTK screenshot or a `<pre>` block; a widget that isn't live exports a placeholder `<div>`.
  - `t`/`T` run `cmacs-org-ex-export-to-text`/`-as-text` (backend `org-ex-text`), which writes a description like `[slider widget: min=0, ...]`.
  - PDF falls back to the text form.

## Ink (cmacs-ink)

Pen-tablet drawing stored as text. It needs SVG support (`--with-rsvg`, Fedora package `librsvg2-devel`) and pgtk. Turn on `cmacs-ink-mode` per buffer (lighter ` Ink`) or `global-cmacs-ink-mode` everywhere.

**Canvas blocks.** Each stroke is one line, so git diffs stay small:

```org
#+BEGIN_INK :id 7e3a-9b21 :w 800 :h 400 :v 1
;; cmacs-ink v1; one stroke per line for git-friendly diffs
(s :t pen :c "#222" :w 2 :p ((123 245 850) (130 250 860)))
#+END_INK
```

- Stroke keys:
  - `:t` is `pen` or `highlighter` (`eraser` strokes are never saved).
  - `:c` is a hex colour; `:w` is the base width.
  - `:p` is a list of `(X Y PRESSURE*1000)` points.
- An optional `:bg "#hex"` pins the canvas colour. Without it the theme's background is used.
- Display: with `cmacs-org-ex-ink-auto-render` on (the default), blocks show as SVG overlays. The file on disk keeps the S-expression text.

**Capture window.** A modal GTK3 window on a nested main loop. The call returns the strokes.

- Keys: `C-RET` commits, `Esc` cancels, `C-z` undoes.
- The toolbar has Pen/Hilite/Eraser, a colour button, a width control and the background colour.
- The tablet's eraser end deletes whole strokes. With `cmacs-org-ex-ink-side-button-erases` on, the pen's side button also erases.
- Under `--gowl`, pressure is fixed at 1.0.

**Marginalia** attach a drawing to one line, shown as an image overlay below it.

- The anchor is the line number plus a SHA1 of that line and its two neighbours.
- When the file changes, the anchor is searched for within `cmacs-ink-marginalia-search-radius` (10) lines. If it is not found, it shows as an `[orphan annotation]`.

**Region ink** draws over a screenshot of a selected region, which `cmacs-frame-screenshot-rect` takes.

- The strokes are painted as a transparent Cairo layer over the live, still-editable text, through the `pgtkterm.c` paint hooks.
- `cmacs-ink-overlay-mode` must be on.
- Knobs: `cmacs-ink-region-default-alpha` (0.85), `-default-colour`, `-search-radius`, `-auto-prune-on-delete`.

**Storage** is set by `cmacs-ink-storage`:

- `auto` (the default) stores annotations inline in Org buffers and in a sidecar for everything else. `inline` and `sidecar` force one or the other.
- Inline means a folded `* cmacs-ink :noexport:` section of `#+BEGIN_INK_MARGINALIA` / `#+BEGIN_INK_REGION` blocks.
- **That section is rewritten whole on every save**: any text in it outside an ink block is deleted.
- The sidecar is `FILE.cmacs-ink`.
- `M-x cmacs-ink-migrate-to-inline` converts a sidecar to the inline section.

| Key (`cmacs-ink-mode-map`) | Command |
|---|---|
| `C-c i c` / `e` / `t` | `cmacs-org-ex-ink-insert` / `-edit` / `-toggle-render` |
| `C-c i a` / `E` / `d` / `l` | `cmacs-ink-marginalia-add` / `-edit-at-point` / `-delete-at-point` / `-list` |
| `C-c i r` / `R` / `D` / `L` | `cmacs-ink-region-annotate` / `-edit-at-point` / `-delete-at-point` / `-list` |
| `C-c i o` / `x` / `g` | `cmacs-ink-overlay-mode` / `cmacs-ink-region-reload` / `cmacs-ink-redraw` |

Also:

- `cmacs-org-ex-ink-render-buffer` and `-unrender-buffer`.
- Defaults: `cmacs-org-ex-ink-default-{width,height,colour,base-width}` and `cmacs-org-ex-ink-highlighter-default-{colour,width}`.
- Ink DEFUNs: `org-ex-ink-strokes-from-string`, `-to-string`, `-to-svg STROKES W H`, `-empty`, `-count`, `org-ex-ink-capture`, `org-ex-ink-capture-with-background`.

**Agents:** the capture window waits for a person drawing, so never call `org-ex-ink-capture` or the edit commands from an RPC. They also open a window on the live session. To read or write ink, parse and serialise the block text with the `strokes-*` DEFUNs.

## Related

- Print to cmacs: `cmacs-ink-region-annotate` draws on imported pages (see [introspection.md](introspection.md)).
- GI calls in widget code: [glib-gobject-gi.md](glib-gobject-gi.md).
- The crispy and bacon runtimes: [crispy-bacon-api.md](crispy-bacon-api.md).
