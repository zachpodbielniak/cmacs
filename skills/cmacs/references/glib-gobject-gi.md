# GLib, GObject and GObject Introspection from Elisp

The three bridges that make any GLib-ecosystem library callable from Lisp: the GLib main-loop integration, the GObject wrapper, and GI (call any typelib function or method).

## How they fit

| Layer | C dir | Gate | Elisp companion |
|-------|-------|------|-----------------|
| GLib loop, D-Bus service, eval dispatch | `cmacs/glib/` | `IS-CMACS-GLIB` | — |
| GObject <-> Lisp (wrapping, properties, signals) | `cmacs/gobject/` | ships with glib; gate on `(fboundp 'gobject-new)` | `lisp/cmacs/cmacs-gobject.el` |
| GObject Introspection | `cmacs/gi/` | `IS-CMACS-GI` | `lisp/cmacs/cmacs-gi.el`, MCP family in `cmacs-gi-tools.el` |

The GLib default context is pumped by Emacs's `pselect()` (`cmacs_glib_prepare` / `cmacs_glib_dispatch` in `cmacs-glib-loop.c`). Every GLib callback — timers, D-Bus, GObject signal closures — runs on the Lisp thread, with `waiting_for_input` cleared and `inhibit-interaction` bound, so an error stays an error and a prompt signals instead of nesting a recursive edit.

## GLib loop primitives (`cmacs/glib/`)

| DEFUN | Use |
|-------|-----|
| `(cmacs-glib-context-p)` | `t` when the GLib integration is active |
| `(cmacs-glib-pending-p)` | pending GLib events? |
| `(cmacs-glib-iteration &optional MAY-BLOCK)` | run one iteration — only when Emacs is NOT in input-wait (bypasses the guard), main thread only (signals elsewhere) |
| `(cmacs-glib-timeout-add MS CALLBACK)` | GLib timeout; CALLBACK (no args) repeats every MS until it returns nil; returns source id |
| `(cmacs-glib-idle-add CALLBACK)` | GLib idle source; removed when CALLBACK returns nil |
| `(cmacs-glib-source-remove ID)` | remove a timeout/idle source |
| `(cmacs-setenv NAME VALUE)` | libc `setenv(3)`; Lisp `setenv` only edits `process-environment`, invisible to C `getenv()` |
| `(cmacs-yaml-parse-file FILE)` | YAML file -> JSON string (feed to `json-parse-string`); needs yaml-glib in the build |

Callbacks are rooted per source (staticpro'd cell), so a bare `lambda` is safe until its source is destroyed. Prefer ordinary Emacs timers for Lisp-only work; reach for these when you must share GLib's clock or interleave with GLib sources.

```elisp
;;; -*- lexical-binding: t; -*-
;; One-shot: return nil so the source is removed after the first run.
(cmacs-glib-timeout-add 2000
  (lambda () (message "2 s elapsed on GLib's clock") nil))

;; Repeating with a counter, removed after 3 ticks.
(let ((n 0))
  (cmacs-glib-timeout-add 500
    (lambda ()
      (setq n (1+ n))
      (message "tick %d" n)
      (< n 3))))                      ; non-nil keeps the source alive

;; Read a YAML config as Lisp data.
(json-parse-string (cmacs-yaml-parse-file "~/.config/cmacs/journal-filters.yaml")
                   :object-type 'alist :array-type 'list)
```

## GObject bridge (`cmacs/gobject/`)

| DEFUN | Use |
|-------|-----|
| `(gobject-new TYPE &rest PROPS)` | instantiate a registered GType by name with property name/value pairs (construct-only ones included); if unregistered, looks up the `_get_type()` via loaded GI namespaces |
| `(gobject-p OBJ)` / `(gobject-type-name OBJ)` | predicate / GType name |
| `(gobject-get OBJ PROP)` / `(gobject-set OBJ PROP VALUE)` | property access |
| `(gobject-connect OBJ SIGNAL FN)` -> id | connect a Lisp function (wrapped in a GClosure, GC-rooted); signals when there is no such signal |
| `(gobject-disconnect OBJ ID)` | disconnect; releases the Lisp ref |
| `(gobject-list-properties OBJ)` / `(gobject-property-info OBJ NAME)` | introspect properties (info is a plist) |
| `(gobject-list-signals OBJ)` | signal names |

Elisp helpers (`cmacs-gobject.el`): `cmacs-gobject-create`, `cmacs-gobject-get-properties`, `cmacs-gobject-set-properties`, `cmacs-gobject-with-properties`, `cmacs-gobject-connect-once`, `cmacs-gobject-connect-all`, `cmacs-gobject-disconnect-all`, `cmacs-gobject-describe`, `cmacs-gobject-is-a`, `cmacs-gobject-type-of`.

Marshalling: boolean <-> `t`/`nil`; int/long/int64/char and unsigned <-> integer (long/64-bit may be bignums; out of range for the type, any width from 8 to 64 bits, signals `args-out-of-range`); float/double <-> float (integers accepted on set); string <-> string (`nil` = NULL); enums and flags <-> integers; objects <-> wrapped GObjects. Emissions from other threads are queued to the cmacs context with copied params — handlers always run on the Lisp thread.

```elisp
;;; -*- lexical-binding: t; -*-
;; Gio types register lazily; loading the namespace lets gobject-new find them.
(gi-require "Gio" "2.0")
(let* ((action (gobject-new "GSimpleAction" "name" "quit"))
       (id (gobject-connect action "notify::enabled"
                            (lambda (&rest _)
                              (message "enabled -> %S"
                                       (gobject-get action "enabled"))))))
  (gobject-set action "enabled" nil)          ; fires the handler
  (message "%s props: %S" (gobject-type-name action)
           (gobject-list-properties action))
  (gobject-disconnect action id))
```

## GObject Introspection (`cmacs/gi/`)

| DEFUN | Use |
|-------|-----|
| `(gi-require NS &optional VERSION)` | load a typelib (`"GLib"`, `"Gio" "2.0"`, ...); signals on failure |
| `(gi-call NS FUNCTION &rest ARGS)` | call a function (`"get_user_name"`) or a type's, constructors included (`"File.new_for_path"`, `"DateTime.new_now_utc"`); loads NS if needed |
| `(gi-method OBJ METHOD &rest ARGS)` | call a method (own type, parents, interfaces) on a wrapped GObject or boxed value |
| `(gi-enum NS ENUM MEMBER)` | enum member -> integer |
| `(gi-list-functions NS)` | function names |
| `(gi-function-info NS FUNCTION)` | signature info |
| `(gi-loaded-namespaces)` / `(gi-describe NS SYMBOL)` | loaded namespaces / alist about a type or function (`kind`, `members`, `methods`, `properties`, `signals`, ...), nil when unknown |

Values: objects/interfaces are wrapped GObjects; registered boxed structs (`GDateTime`, `GBytes`, `GMainContext`, ...) are wrapped boxed values usable as method instances or struct params; a plain C struct with no GType comes back `nil`. Enum arguments are integers or names (`'sha256`), flags also lists of names; both come back as integers. Arrays are lists/vectors (bytes: strings), their lengths are neither passed nor returned. Out arguments are returned: `(VALUE OUT...)`, or the out argument alone when there is no value and only one. Callbacks, hash tables, struct arrays and in-out structs are refused by name with `gi-error`. `GType` is a type-name string, `gunichar` a character. Ownership follows annotations (`transfer full` returns are released once wrapped; `transfer full` arguments are copied or referenced). 64-bit integers may be bignums. An integer outside its type's range, 8 to 64 bits wide, signals `args-out-of-range` (-1 for a `guint` is an error); flags alone also accept a negative 32-bit mask.

`cmacs-gi.el` layer: `(cmacs-gi-require NS &optional VERSION)` additionally defines `ns-function-name` wrappers for every function (`GLib.get_user_name` -> `glib-get-user-name`), plus `cmacs-gi-call`, `cmacs-gi-method-call`, `cmacs-gi-enum-value`, `cmacs-gi-describe-function`, `cmacs-gi-list-namespace-functions`, `cmacs-gi-with-namespace`, `cmacs-gi-loaded-p`.

```elisp
;;; -*- lexical-binding: t; -*-
(gi-require "GLib")
(gi-call "GLib" "get_user_name")             ; => "alice"
(gi-enum "GLib" "ChecksumType" "sha256")     ; => 2
(gi-call "GLib" "compute_checksum_for_string"
         (gi-enum "GLib" "ChecksumType" "sha256") "hello" -1)

;; Generated wrappers
(cmacs-gi-require "GLib")
(glib-get-host-name)
```

`Libregnum` and `Graylib` are linked into the binary; the build makes typelibs for them that name no shared library (`src/cmacs-typelibs`, installed in `$libdir/cmacs/girepository-1.0`), and the bridge looks there first, with no environment variable. Do not add their `.so` to `LD_LIBRARY_PATH` (a second copy re-registers GTypes and crashes).

## Remote access to GI

- MCP: `gi_list_namespaces` (loaded ones), `gi_list_functions`, `gi_describe` (type or function: members, methods, properties, signals), `gi_call` (`{"namespace":"GLib","function":"get_host_name","args":[]}`; args are strings; load the namespace first, e.g. via `eval`).
- D-Bus `org.cmacs.Editor1`: `GiRequire(s ns, s version)`, `GiCall(s ns, s function, as args)`, `GiListFunctions(s ns)`.
- C / crispy: the `CmacsApiDirectDispatch` table exposes `gi_require`, `gi_call`, `gi_list_functions`.

```bash
gdbus call --session --dest org.cmacs.Editor --object-path /org/cmacs/Editor \
    --method org.cmacs.Editor1.GiCall GLib get_user_name "@as []"
```

## Pitfalls

- `(cmacs-feature-p 'gobject)` is always nil — gate on `(fboundp 'gobject-new)`.
- A `Lisp_Object` you stash in GLib memory from C needs `staticpro`/specpdl protection; the bridges do this for you, your own C does not.
- Never block inside a GLib callback under `--gowl`: it is the compositor's thread.
- Creating GTK widgets is only meaningful under the pgtk build (GTK3); prefer GLib/Gio types for headless code and tests.

## Read more

- `doc_org/cmacs/glib.org`
- `doc_org/cmacs/gobject.org`
- `doc_org/cmacs/gi.org`
- `doc_org/cmacs/cmacsgi.org`
- `doc_org/cmacs/api.org`
- `doc_org/cmacs/dbus/interfaces.org`
