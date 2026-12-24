# Testing and debugging cmacs

How to run the ERT suites, the end-to-end rig, gowl's GTests and the perf harness — and how to make sure a result is real — plus how to debug crashes.

## Rule zero: is the tree fresh?

A stale artifact does not make a test fail, it makes it pass (or fail somewhere unrelated) against code no longer on disk. Before trusting ANY result:

```bash
just verify-fresh            # report stale artifacts + the command that rebuilds each
just verify-fresh --fix      # rebuild them
admin/cmacs-verify-fresh.sh --list   # artifact classes (src-link, api-so, bacon-modules, gowl-*, dep-*, lisp-elc, test-elc, ...)
```

`check-cmacs` and `just test-gowl` already run it as `--gate`. `CMACS_SKIP_FRESH_CHECK=1` runs anyway (knowingly stale). Other staleness traps:

- Test `.elc` load in preference to `.el` unless `TEST_LOAD_EL=yes`; symptom: `void-variable` on a macro-defined test symbol in suites you never touched. `rm -f test/cmacs/*.elc` is the manual escape. After an upstream merge, re-run `./config.status test/Makefile` if the `## CMACS:` hunk was dropped.
- `git stash` does not revert Elisp (`.elc`/`.eln` survive). Prove "pre-existing" with a worktree at the older commit, or bind the feature off.
- A new bundled archive or module rule in `src/Makefile.in` needs `FORCE`, or make only asks whether the file exists — see `build-install.md`.
- A restored tarball keeps old mtimes, so make thinks objects are newer than sources.

## ERT suites (`test/cmacs/`)

| Command | Runs |
|---------|------|
| `make -C test check-cmacs` (= `just test`) | every `test/cmacs/*.el` |
| `make -C test cmacs-gowl-tests` | one file (alias defined per test file, with or without the `cmacs/` dir) |
| `make -C test check-cmacs SELECTOR='"^cmacs-gowl-test-"'` | ERT selector across the suite |
| `TEST_LOAD_EL=yes make -C test cmacs-podomation-tests` | force loading `.el`, not `.elc` |
| `just test-all` | `test-gowl` + `test-graphcore` + `test` |

A pass requires exit 0 AND a log per file: "0 unexpected" while a test file never compiled is a hollow pass. Read `test/cmacs/<file>.log`.

```bash
just verify-fresh && make -C test cmacs-defsym-tests
TEST_LOAD_EL=yes make -C test cmacs-gowl-tests; echo "exit=$?"
```

### Writing tests: gate on the primitive

- Skip on what actually exists: `(skip-unless (fboundp 'gobject-new))`, not `(cmacs-feature-p 'gobject)` — `gobject` is not a feature name, and that gate silently skipped every GObject test for months. A log that says "N skipped" for a built subsystem has this bug.
- `(require 'cmacs)` in each file before using `cmacs-feature-p`.
- `cl-letf` stubs of C DEFUNs need `&rest` arity (only fails under `check-cmacs`).
- Never pop windows on the live session; anything GUI/compositor goes through the rig or a private headless gowl.
- Guard tests exist for invariants (duplicate DEFSYMs, gowl lock coverage, wire schema in `test/cmacs/data/mcp-wire-schema.json`); a failure there is a real bug in your change, not a flaky test.

```elisp
;;; -*- lexical-binding: t; -*-
(require 'ert)
(require 'cmacs)

(ert-deftest cmacs-mything-test-roundtrip ()
  "The YAML primitive returns JSON text."
  (skip-unless (fboundp 'cmacs-yaml-parse-file))
  (let ((f (make-temp-file "cmacs-test" nil ".yaml" "a: 1\n")))
    (unwind-protect
        (should (equal (json-parse-string (cmacs-yaml-parse-file f)
                                          :object-type 'alist)
                       '((a . 1))))
      (delete-file f))))
```

## The rig: end-to-end on a private headless session

`test/cmacs/cmacs-rig*.el` starts a CHILD `cmacs --gowl` on the headless backend with its own runtime dir, HOME, XDG dirs and D-Bus, and drives it over its real MCP socket and bus, plus a raw text-input-v3 client (`cmacs-rig-field.c`, built at run time). It refuses to touch the live session (`cmacs-rig--assert-private`, whitelisted environment, kills only by PID).

```bash
just test-rig                         # whole file (~2 min)
just test-rig 'edit-field'            # tests matching a regexp
just test-rig '' /tmp/rig-shots       # save a PNG per scenario step
CMACS_RIG_KEEP=1 just test-rig        # keep the rig dir (logs) for inspection
```

Env: `CMACS_RIG` (set by the recipe), `CMACS_RIG_SHOTS`, `CMACS_RIG_KEEP`, `CMACS_RIG_RENDERER` (`pixman` default, `gles2`), `CMACS_RIG_DISABLE`. Needs gcc, pkg-config, wayland-scanner, wayland-protocols, dbus-daemon, timeout. Not part of `check-cmacs`.

Write a case with `cmacs-rig-deftest`; drive with `cmacs-rig-call` / `cmacs-rig-tool-text` (as an MCP agent), `cmacs-rig-eval` (MCP `eval`: `inhibit-interaction` and redaction active, dynamic binding), `cmacs-rig-do` (as the person at the keyboard), `cmacs-rig-dbus`; wait with `cmacs-rig-wait-for`, never sleep in the child; name created things `rig-...`. Any feature reachable over MCP, D-Bus or a gowl key deserves a rig case — unit tests that stub the C passed while the wire path was broken.

## Other suites

| Command | What |
|---------|------|
| `just test-gowl` | builds gowl, gates freshness of `gowl-release,gowl-modules-release`, runs gowl's GTest suite |
| `just test-graphcore` | pure-C graph/layout GTests (`make -C cmacs/graphcore/tests check`), headless |
| `make -C deps/gowl test` | gowl tests directly (only `make test` builds gowl's tests) |

## Performance: `just perf-compare`, not a stopwatch

`admin/cmacs-perf.sh` runs deterministic workloads (batch or a real `-nw` frame), keeps a sample only when the workload proves its result, and counts instructions/cycles with `perf stat` over the timed window only. Gate on cycles; wall time on this host is polluted by concurrent image builds. The baseline must be its own build tree (a worktree), never an old `src/emacs-32.0.50.N`, and taken at the same merge-base.

```bash
just perf-list
just perf-compare bytecode-call-loop scrolling --baseline ../cmacs-base/src/emacs --samples 9 --cpu 3
just perf-suite --baseline ../cmacs-base/src/emacs
just perf-profile scrolling
```

## Known-failing upstream test

`emacs-tests/seccomp/allows-stdout` dies with SIGSYS (exit 159) by design: the seccomp filter whitelists an upstream-shaped Emacs's startup syscalls, and cmacs's GLib/wlroots init exceeds it. Not a regression. To prove another post-merge failure is pre-existing, run it against the newest `src/emacs-32.0.50.N` predating the merge.

## Debugging crashes

| Symptom | Usual cause |
|---------|-------------|
| SIGABRT in `signal_or_quit`, "Fatal error 6: Aborted" | Lisp error during GLib dispatch with `waiting_for_input` set |
| Backtraces vary run to run | duplicate symbols from vendored static libs (never `-z muldefs`) |
| Crash in GC / `mark_object` | unprotected `Lisp_Object` in GLib memory |
| SIGSEGV with specpdl garbage | Lisp ran off the main thread (gowl dispatch thread, worker) |
| Segfault loading a `.eln` | stale native code after a DEFUN change |
| `--gowl` session freezes | an unlocked compositor access, or a blocking eval on the compositor thread |

Workflow:

```bash
just last-coredump                         # coredumpctl list for src/emacs
just last-crash                            # quick backtrace of the latest crash
coredumpctl dump --output=/tmp/emacs-core  # then hand it to the gdb-debugger agent
just debug-last-crash                      # gdb on the latest core with debug info
```

Then launch the `gdb-debugger` agent (`.claude/agents/gdb-debugger.md`): it knows `Lisp_Object` decoding and cmacs internals and drives the gdb MCP server (`gdb_load_core`, `gdb_backtrace`, `gdb_glib_print_gobject`, ...).

Live `--gowl` diagnostics (read-only, prefer these over evals): `just gowl-pid`, `just thread-dump-gowl`, `just gowl-bt-main`, `just strace-gowl`. Never pattern-kill (`pkill -f`/`killall`) — this host runs image builds whose command lines match; kill the PID you started, and remember a signalled buildah may die seconds later. Under a dev build, `--enable-cmacs-deps-debug` gives `-O0 -g3` deps for gdb and `cintrospect` (`emacsctl c ...`, MCP `cmacs_c_*`).

## Read more

- `doc_org/cmacs/build.org`
- `doc_org/cmacs/cmacs-rig.org`
- `doc_org/cmacs/perf.org`
- `doc_org/cmacs/cintrospect.org`
- `doc_org/cmacs/cpatch.org`
- `doc_org/cmacs/cmacs-upstream-changes.org`
