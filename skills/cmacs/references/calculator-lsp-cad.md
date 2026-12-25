# Calculator, in-binary LSP, CAD

How to use and drive the calculator (a GNU Calc wrapper), the `--cmacs-lsp` language servers, and parametric CAD.

## Calculator (`--with-cmacs-calculator`, default-on)

The engine is Elisp over GNU Calc. Never edit `lisp/calc/`. The C half adds `emacs --calc`, the libregnum chart bridge and the MCP tools. It has 121 calculators (financial, physics, relativity, tax), each defined with `cmacs-calculator-defcalc`, which uses Calc's `defmath`. Each one composes inside any expression.

### Corrected semantics (the reason this subsystem exists)

| Trap in stock Calc | cmacs behaviour | Knob |
|---|---|---|
| `2/3*4` = `2/(3*4)` | left to right: 2.667 | `cmacs-calculator-multiplication-has-precedence` (nil) |
| angles in degrees | radians | `cmacs-calculator-angle-mode` (`rad`/`deg`/`hms`) |
| `let`-bound modes ignored | modes passed in `calc-eval`'s list form | MODES arg of `cmacs-calculator-eval` |
| `e^(i*pi)` stays symbolic | forced through `evalv` → `-1.` | — |
| bad input returned unevaluated | signals `cmacs-calculator-error`; `1/0` → `uinf` | `cmacs-calculator-strict`, `cmacs-calculator-infinite-mode` |

- Never wrap `let` around `cmacs-calculator-eval` to set modes. Pass MODES instead.
- The list form sets Calc mode variables globally for the session (stock Calc behaviour), so a later plain `M-x calc` inherits the corrected modes.
- Physics functions take SI units and radians, with no unit tracking. Relativity functions take beta (0.9 means 0.9c), not a speed.
- The `loan*` wrappers return positive magnitudes. Raw `pv`/`fv`/`pmt` use the signed cash-flow convention.

### Surfaces

| Surface | How |
|---|---|
| Landing page | `M-x cmacs-calculator` → `*cmacs-calculator*`; `RET` opens a pre-filled sheet |
| Sheet (`.calc`) | `cmacs-calculator-sheet-mode`: `C-c C-c` eval buffer, `C-c C-e` line, `C-c C-k` strip results, `C-c C-p` plot, `C-c C-s` toggle symbolic |
| Inline, any mode | `C-c =` → `cmacs-calculator-eval-dwim` (region, or expression at point) once global `cmacs-calculator-inline-mode` is on (off by default) |
| CLI | `emacs --calc EXPR` (one shot) / `emacs --calc` (REPL: `:prec N`, `:deg`, `:rad`, `:help`, `:quit`) |
| Lisp | `cmacs-calculator-eval`, `cmacs-calculator-eval-symbolic`, `cmacs-calculator-convert-units`, `cmacs-calculator-to-base-units` |
| MCP / brigade | `calc_eval`, `calc_eval_symbolic`, `calc_convert_units`, `calc_list`, `calc_describe` (all read-only) |

Sheet facts:
- `NAME := EXPR` bindings are local to the sheet.
- A failing line annotates as `⇒ error: …` and evaluation carries on.
- The idle evaluator never touches the line point is on.

### Charts

- `cmacs-calculator-chart-backend` takes `auto` (default: SVG, else unicode), `svg`, `unicode` or `libregnum`.
- `libregnum` is GPU-drawn and opens its own buffer through `cmacs-calculator-chart-open`. It needs libregnum and a display, and is 2D only.
- `cmacs-calculator-plot`, `cmacs-calculator-chart-sample` and `cmacs-calculator-chart` take series plists: `(:name … :points ((x . y) …) :color …)`.
- Other knobs: `cmacs-calculator-chart-width`, `-height`, `-samples`.

### Examples

```elisp
;;; -*- lexical-binding: t; -*-
(require 'cmacs-calculator)
(cmacs-calculator-eval "loanpmt(300000, 0.065, 30)")      ; ⇒ "1896.2040701"
(cmacs-calculator-eval-symbolic "deriv(x^3 + sin(x), x)") ; ⇒ "3 x^2 + cos(x)"
(cmacs-calculator-convert-units "100 km/hr" "m/s")       ; ⇒ "27.7777777778"
(condition-case err
    (cmacs-calculator-eval "foo(1)")
  (cmacs-calculator-error (message "rejected: %S" err)))
(cmacs-calculator-chart-sample "sin(x)" "x" 0 6.283 5)   ; ⇒ ((0.0 . 0.0) …)
```

```json
{"name": "calc_eval", "arguments": {"expression": "bscall(100,100,0.05,0.2,1) - bsput(100,100,0.05,0.2,1)"}}
{"name": "calc_convert_units", "arguments": {"expression": "2 * G * 1.989e30 kg / c^2"}}
{"name": "calc_list", "arguments": {"category": "relativity"}}
```

```sh
./src/emacs --calc "sqrt(5/3*3^4)"          # 11.6189500386
printf '2+2\n:deg\nsin(90)\n' | ./src/emacs --calc
./src/emacsctl tool calc eval --expression 'sqrt(5/3*3^4)'
./src/emacsctl tool calc convert-units --expression '60 mph' --units m/s
```

The tax family is informational and not tax advice. Say so whenever you relay a tax result.

## In-binary LSP (`--with-cmacs-lsp`, default-on)

- `emacs --cmacs-lsp LANG` runs a pure C/GLib JSON-RPC server over stdio, with no Lisp VM (the `--bacon` never-return model). Stdout carries protocol only and logs go to stderr.
- `emacs --cmacs-lsp` alone, or with an unknown LANG, lists the compiled-in servers on stderr and exits 1.
- The first server is `gnucalc`, for `.calc` sheets. It provides completion (415 built-ins, every calculator, constants, units, sheet `:=` variables), hover, signatureHelp, definition, documentSymbol, semanticTokens, and lexical diagnostics only.
- Inside cmacs, eglot starts automatically on `.calc` files (`cmacs-lsp-auto-start`; set it to nil to start by hand).
  - Flymake keeps the native validator, which is deeper than the server's lexical pass.
  - Completion (capf) and eldoc switch to eglot.
- Docs render in a child frame at point. Knobs: `cmacs-lsp-doc-frame`, `cmacs-lsp-doc-idle-delay`, `cmacs-lsp-doc-frame-max-lines`, `cmacs-lsp-doc-frame-max-columns`.
- Lisp helpers: `cmacs-lsp-available-p`, `cmacs-lsp-binary`, `cmacs-lsp-server-command`, `cmacs-lsp-register-eglot`, `cmacs-lsp-ensure`.
- The data table `cmacs/lsp/cmacs-lsp-gnucalc-data.h` is generated. Regenerate it after a calculator or registry change:

```sh
src/emacs -Q -batch -L lisp/cmacs -L admin \
  -l cmacs-calc-builtins-catalog -f cmacs-calc-builtins-generate-lsp-data
```

The ERT `cmacs-lsp-tests-gnucalc-data-in-sync` fails on drift. For an external editor, point the client at `emacs --cmacs-lsp gnucalc`.

```elisp
;;; -*- lexical-binding: t; -*-
;; Register eglot by hand without auto-connecting on every visit.
(setq cmacs-lsp-auto-start nil)
(with-eval-after-load 'cmacs-calculator-sheet
  (cmacs-lsp-register-eglot 'cmacs-calculator-sheet-mode "gnucalc"))
```

## CAD (`--with-cmacs-cad`)

- Needs `--with-cmacs-libregnum` and `--with-cmacs-glib`. It is in the Justfile/Containerfile flag set. Check `IS-CMACS-CAD` before assuming it is present.
- Kernel is cad-glib (OpenCASCADE B-rep by default, Manifold mesh, SolveSpace sketches).
- Part languages: `.cad` (s-expression DSL, `cmacs-cad-mode`) and `.ccad` (crispy C calling `cad_*`, `cmacs-cad-crispy-mode`).
- `.ccad` is unsandboxed C: tools write it but cannot run it until the user agrees (`C-c C-c`). Agents should write `.cad`. The yes covers that text at that path (`cmacs-cad-trust-file`; `M-x cmacs-cad-forget-code` takes every yes back), not what it `#include`s. A `.cad` part can read files only through `(import "...")`.
- `.stl`/`.obj`/`.step`/`.iges`/`.3mf` files open in `cmacs-cad-model-mode`, a print-prep workbench.

| Key | Command |
|---|---|
| `C-c C-c` | `cmacs-cad-eval-buffer` (async; also on save with `cmacs-cad-eval-on-save`) |
| `C-c C-p` / `C-c C-i` | `cmacs-cad-show-params` / `cmacs-cad-show-inspect` |
| `C-c C-m` / `C-c C-s` | `cmacs-cad-measure` / `cmacs-cad-section-at` |
| `C-c C-e` | `cmacs-cad-export-part` (STL/OBJ/STEP/IGES/GLB) |
| `C-c C-r` | `cmacs-cad-render-still`: photoreal PNG, path-traced by a child process |
| `C-c C-v` | `cmacs-cad-workbench` (opens on its own, for a `.ccad` only once the user let it run, unless `cmacs-cad-auto-workbench` is nil) |

- Lisp DEFUNs: `cmacs-cad-eval`, `cmacs-cad-params`, `cmacs-cad-inspect`, `cmacs-cad-section`, `cmacs-cad-export`. Errors signal `cmacs-cad-error` with a source location.
- Evaluation is debounced by `cmacs-cad-eval-debounce`. `cmacs-cad-after-eval-hook` runs after each evaluation.
- Stills (`cmacs-cad-render.el`, `cmacs-libregnum-still.el`, `doc_org/cmacs/cmacs-stills.org`): `cmacs-cad-render-start`, `cmacs-cad-export-gltf`; levels with `M-x cmacs-libregnum-render-still` / `-still-wallpaper` / `-still-cancel` and `cmacs-libregnum-still-start` (`:hour :sky :scenery :camera`). A level with compiled scripts is refused unless `cmacs-libregnum-still-allow-native`.
- Org Babel: `cad` and `ccad` src blocks take `:var`, `:file out.png`, `:export out.stl` and `:bom NAME`. A `ccad` block asks before it runs.

### Vibe-CAD tools (MCP, brigade, `emacsctl tool cad …`)

| Tool | Notes |
|---|---|
| `cad_open`, `cad_get_source`, `cad_eval`, `cad_params`, `cad_inspect`, `cad_feature_tree`, `cad_section`, `cad_printers` | read |
| `cad_set_source` (`path`, `source`), `cad_patch_source` (`path`, `old`, `new`) | destructive, irreversible, `:confirm ask`. `old` must occur exactly once |
| `cad_export` (`path`, `out`, `format`), `cad_slice` (`path`, `timeout`) | write files; slicing waits, default 300 s |
| `cad_snapshot` | C tool; returns an inline PNG of the workbench and puts the windows back |
| `cad_render_still` (`path`, `out`, `part`, `assembly`, `material`, `width`, `height`, `samples`, `azimuth`, `elevation`) | photoreal PNG file, no window touched; half a minute to minutes. One at a time |
| `cad_print` (`printer`, `gcode`, `start`, `confirm`) | uploads only. A print **starts only when both** `start` and `confirm` are true |
| `cad_assembly_info` / `_bom` / `_interference` / `_set_joint` | assemblies |

Loop: `cad_set_source` → `cad_inspect` or `cad_snapshot` → repeat → `cad_slice` → `cad_print` with `start:false` → a human confirms. Never pass `start:true, confirm:true` on your own. A started print is physical and cannot be undone.

```json
{"name": "cad_patch_source", "arguments": {"path": "~/cad/bracket.cad", "old": "(defparam thickness 4.0", "new": "(defparam thickness 5.0"}}
{"name": "cad_inspect", "arguments": {"path": "~/cad/bracket.cad"}}
{"name": "cad_print", "arguments": {"printer": "mk4", "gcode": "/tmp/bracket.gcode", "start": false}}
```

```sh
./src/emacsctl tool cad params --path ~/cad/bracket.cad
./src/emacsctl tool cad printers
```

## Read more

- doc_org/cmacs/calculator/index.org
- doc_org/cmacs/calculator/catalog.org
- doc_org/cmacs/calculator/builtins.org
- doc_org/cmacs/calculator/constants.org
- doc_org/cmacs/calculator/reference.org
- doc_org/cmacs/lsp.org
- doc_org/cmacs/cmacs-cad.org
