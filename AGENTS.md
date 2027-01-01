# cmacs — GNU Emacs with GLib/GObject/Wayland integration

This is a personal fork.  LLM-assisted code, documentation, reviews, and
planning are welcome here.  Implement requested changes and run relevant
checks, respecting any more specific instructions in subdirectories.

cmacs embeds GLib/GObject, a Wayland compositor, AI, a web browser, and more into
GNU Emacs as C primitives (DEFUNs). This file is the orientation map plus the
invariants you must not break — detailed per-subsystem notes live in
`doc_org/cmacs/*.org`, `doc/cmacs/cmacs.texi`, and the Claude memory files.

## Upstream merge discipline (IMPORTANT)

cmacs tracks upstream GNU Emacs and merges it in every few weeks. Keep merges painless:

- **Put new features in NEW files** under `cmacs/<subsystem>/` and `lisp/cmacs/` — never
  spread a feature across upstream Emacs sources.
- **Minimize edits to upstream files** (`src/*.c`, `lisp/*.el`, `src/Makefile.in`, …).
  When you must touch one, make the change as small and guarded as possible — ideally a
  single call into a `cmacs_*` function defined in a new file — and comment it clearly so
  it's trivial to re-apply across a merge.
- Every new subsystem must be `--with-cmacs-*` / `--enable-cmacs-*` gated and
  self-contained, so an upstream-style build with cmacs off still works.
- **Every new `--with-cmacs-<name>` / `--enable-cmacs-<name>` option MUST also add an
  `IS-CMACS-<NAME>` flag** in `cmacs/core/cmacs-features.c` — a literal `DEFVAR_BOOL`
  (make-docfile parses it textually, so no macro wrapper), the lower-case
  `is-cmacs-<name>` alias, and a `cmacs_feature_names[]` entry, all under the same
  `#ifdef HAVE_CMACS_<NAME>`. That file is the single source of truth for "what's
  compiled in" (see *Feature flags* below). Keep it in sync when adding/removing/renaming
  a configure option — the D-Bus instance list and `cmacs.el` derive from it.
- **Every new `--with-cmacs-<name>` / `--enable-cmacs-<name>` option MUST be added to the
  DEFAULT build**, not merely defined in `configure.ac`. cmacs ships with the full feature
  set on by default, so a new flag has to be inserted everywhere the default flag set is
  enumerated — otherwise the feature silently never builds in CI, containers, or a normal
  `just` build. The canonical locations (add the flag next to the other `--with-cmacs-*`
  entries in each): `Containerfile` (the `./configure` line), `Justfile`
  (`configure_flags :=` — the single source of truth for every `just` recipe incl.
  `just bootstrap`), `README.org` (both `./configure` blocks **and** the per-flag bullet
  list), this `AGENTS.md` (the *Build* `./configure` block **and** the *Subsystems* table),
  `doc/cmacs/cmacs.texi` (the configure `@example`), and `doc_org/cmacs/build.org` (the
  configure example **and** the *Configure Flags* table), and the `/cmacs` agent skill
  (a row in the *Feature routing* table of `skills/cmacs/SKILL.md` naming the feature
  as a `code span`, plus its `skills/cmacs/references/*.md`). Grep for the previous flag
  you added (e.g. `--with-cmacs-vidstudio`) to find every spot.
- **Keep the `/cmacs` agent skill in sync, constantly (IMPORTANT).** `skills/cmacs/` is
  the agent-facing map of everything cmacs adds to GNU Emacs, and agents trust it: a
  feature it does not mention is a feature they will conclude does not exist and
  reimplement, and a name it gets wrong is a call that fails. So **every change that
  adds, renames, removes or changes the behaviour of something a user or agent can
  reach updates the skill in the same commit** -- a subsystem, configure flag, DEFUN
  family, user-facing command or defcustom, MCP tool family, `emacsctl` verb, D-Bus
  interface, key binding, launch mode (`--gowl`, `--lrg`, ...), invariant or safety
  rule. Edit the `references/*.md` file for that area (each lists the `doc_org` files
  it summarises), the *Feature routing* table in `SKILL.md` when routing changes, and a
  `templates/*.template` when a config idiom it shows changes. Names in the skill must
  be real (grep them); stale skill content is a bug like any other. `make check-skill`
  validates the bundle and `test/cmacs/cmacs-skill-tests.el` fails when a feature in
  `cmacs_feature_names[]` has no routing row -- that guard covers only the feature
  list, everything else is on you. `make install-skills` refreshes the installed copy.
  **The skill records the commit it was last checked against**: the `synced-to:` line
  at the end of `SKILL.md`. `make skill-drift` (`admin/cmacs-skill-drift.sh`, `--log`/
  `--stat`/`--diff`) lists every change since that commit outside `skills/` -- the
  to-do list for a catch-up. After bringing the skill up to date for everything up to
  HEAD, run `admin/cmacs-skill-drift.sh --stamp` and commit it with the skill edits. A
  commit that only partly updates the skill does NOT move the stamp. `make check-skill`
  refuses a missing stamp, or one that is not in HEAD's history.

Current upstream touch-points (keep minimal): `process.c` pselect hooks (GLib loop),
`src/eval.c` `probably_quit` (no signal handling while input is blocked, where GTK runs a
D-Bus call's Lisp; without it such Lisp is ten times slower),
`src/pgtkterm.c` paint hooks (video / libregnum / ink overlays), `src/emacs.c` early
`main()` hooks (`--bacon` / `--gowl` entry, JSC GC-signal redirect) plus the guarded
`syms_of_/init_cmacs_*` block (which now also makes one unconditional
`syms_of_cmacs_features ()` call), `src/lisp.h` (cmacs `syms_of_*` prototypes),
`src/comp.c` (`F_RELOC_MAX_SIZE` raised to 8192; `load_comp_unit` publishes a unit only
*after* the ABI-hash check, so a stale `.eln` is an error every time instead of a
segfault on the second load), and `cmacs_comp_swap_primitive` (cpatch), which changes a primitive's slot in the function link table so C patching reaches native code,
`src/Makefile.in` (linking; `CMACS_CORE_OBJ` always links `cmacs-features.o`). Each hunk
is marked `/* CMACS: ... */`; the full catalogue with rationale is
`doc_org/cmacs/cmacs-upstream-changes.org` (and the *Upstream Changes* chapter in the manual).

## Build

From a fresh clone, `just bootstrap` is the whole thing — it runs `install-deps`
(system packages), `admin/cmacs-submodules.sh`, `autogen`,
`configure` with the flag set below, `clean-stale-lisp`, and `make`. It is
idempotent, so re-running it on a built tree is cheap. Distro detection reads
`ID` then `ID_LIKE` from `/etc/os-release` (so Omarchy/CachyOS/Nobara/Pop!_OS
derivatives work), then falls back to whichever package manager is on `PATH`.
Versioned package names (`wlroots0.20` — Arch has no unversioned `wlroots`;
`libwlroots-0.NN-dev`; `libgccjit-NN-dev`) are probed against the local index,
never hard-coded, and an unknown name is skipped with a warning rather than
aborting the whole transaction. **`just check-deps` (`./install-deps --check`)
reports every unsatisfied build dep at once** — use it instead of rebuilding to
discover them one at a time. The package step is the only part needing sudo;
`CMACS_SKIP_INSTALL_DEPS=1 just bootstrap` skips it for CI/immutable hosts.

The steps by hand:

```bash
./install-deps            # system deps (Fedora, Ubuntu, Arch, macOS, FreeBSD)
./autogen.sh              # first time only
./configure --with-pgtk --with-cairo --with-dbus --with-harfbuzz \
            --with-modules --with-native-compilation=aot \
            --with-tree-sitter --with-xwidgets \
            --with-cmacs-glib --with-cmacs-gi ... --with-cmacs-gnuseye \
            --with-cmacs-roamgraph \
            --with-cmacs-secondbrain \
            --with-cmacs-office \
            --with-cmacs-lrgscript \
            --with-cmacs-screensaver --with-cmacs-gsurf --with-cmacs-emacsctl \
            --with-cmacs-lrgterm --with-cmacs-lrgvr --with-cmacs-imgedit \
            --with-cmacs-vidstudio --with-cmacs-transcode \
            --with-cmacs-transcribe \
            --with-cmacs-journal \
            --with-cmacs-calculator \
            --with-cmacs-lsp \
            --with-cmacs-dbexplorer \
            --with-cmacs-clawtilla \
            --with-cmacs-stickers \
            --with-cmacs-lattice \
            --with-cmacs-spacemouse \
            --with-cmacs-camera \
            --with-cmacs-handtrack \
            --with-cmacs-lql \
            --with-cmacs-tallow \
            --with-cmacs-cad \
            --with-cmacs-libresearch \
            --with-cmacs-sherpa \
            --with-cmacs-ai-brigade \
            --enable-cmacs-cpatch \
            --enable-cmacs-deps-debug  # in-house deps -O0 -g3 DWARF (gdb + cintrospect), libregnum stays -O2 (CMACS_LIBREGNUM_BUILDTYPE); full set: README.org
make -j$(nproc)           # builds deps + emacs
just run                  # run it
```

**Talking to a running instance (`emacsctl`).** `src/emacsctl` (alias `cmacsctl`) is a
standalone D-Bus CLI to a live cmacs — use it to introspect/drive a running
`emacs --gowl` session (e.g. the GDM "CMacs (Debug)" seat session) without the MCP
server. `./src/emacsctl eval '(EXPR)'` is the universal gateway (returns the printed
value); also `instances`, `logs`/`events` (firehose), `repl`, and groups like
`get clients`, `var`, `buffer`, `c` (C introspection). For gowl, eval specific
`gowl-*` DEFUNs: `'(gowl-focused-client)'`, `'(gowl-list-monitors)'`,
`'(gowl-list-keybinds)'`.

**DANGER — a `--gowl` instance IS the user's desktop session.** `emacsctl eval`
runs **synchronously in the compositor's main thread**. Any eval that blocks (a full
`mapatoms` symbol-table scan, a long loop, `(gowl-list-modules)`) or errors can hang
or crash the compositor — which kills the entire Wayland session and every app in it
(this has happened). Rules when a `--gowl` session is live: (1) only tiny, O(1),
read-only evals — never `mapatoms`/unbounded loops/anything touching all
buffers/symbols; (2) never eval anything that can signal an error mid-compositor;
(3) prefer **static source analysis** over live probing; (4) if you genuinely need
runtime state, hand the user a one-liner to run themselves and paste back, rather
than firing it at their desktop. When unsure, don't eval — read the code.

cmacs features are all `--with-cmacs-*` / `--enable-cmacs-*`, auto-detect system
packages, and fall back to bundled `deps/` submodules. `just run` (and `just gowl`)
are preferred over `src/emacs`: they export `CMACS_MODULE_DIR` (bacon `cmacsgi`),
`CMACS_GSURF_MODULE_DIR` (gsurf modules), `CMACS_GOWL_MODULE_DIR`
(`deps/gowl/build/release/modules`) and `GOWL_MENU_FILE` (the tree's
`deps/gowl/data/menu.yaml` -- an installed one otherwise wins) so local testing always
loads the freshly-built modules and data instead of any system-installed copy. Bare `src/emacs` is fine for plain
editing (it still finds in-tree gowl modules via the relative dev-build path, but
the env var is the explicit override — see `cmacs_gowl_find_module`).

**`gowl-stop` and what the compositor owns.** gowl's compositor only *borrows* its config and module manager, so cmacs hands its references to the compositor as object data on both launch paths (`cmacs_gowl_hand_over_config_and_modules`, called by `Fgowl_start` and the `--gowl` branch of `main()`); they are released at the end of the compositor's finalization, in gowl's `main()` order. Replacing the config (`gowl-reload-config` with no file) goes through `cmacs_gowl_replace_config`, which swaps under the gowl lock and releases the old one; gowl's own `reload_config` keybind releases only configs the compositor made itself. Never free them separately in `gowl-stop`: `gowl-compositor` gives Lisp a strong reference, and an uncollected wrapper keeps the compositor alive past `gowl-stop`, to be finalized later against whatever was freed. `gowl-stop` dispatches every module's shutdown hook while the compositor is alive, then resets cmacs's per-compositor statics in `cmacs_gowl_forget_compositor_state` — add any new ones there, or the next `gowl-start` inherits them (stale clipboard handler ids made `gowl-clipboard-watch` connect nothing). `test/cmacs/cmacs-gowl-tests.el` runs real headless start/stop cycles in a child cmacs.

**The gowl lock, and which thread you are on.** The dispatch thread holds the recursive `cmacs_gowl_mutex` across every `wl_event_loop_dispatch`, so anything running on Emacs's thread that touches compositor state has to take that same lock. The config matters most: it is not merely mutated but *replaced* — by `gowl-reload-config` with no file, and by gowl's own reload keybind — so an unlocked read can land on a config that is being released underneath it. In a DEFUN use `cmacs_gowl_lock_scoped()`, which takes the lock and records the release on the specpdl; these bodies signal (`error` for no config, an unparseable key, an unknown property) and `error` longjmps straight past any unlock written after the body, leaving the mutex held and wedging the dispatch thread — a frozen desktop, strictly worse than the race. Every exit then returns through `unbind_to (count, ...)`. The RPC functions in `cmacs/glib/cmacs-eval-dispatch.c` (D-Bus, MCP, bacon, podomation) run on the same thread and take the same lock, with a plain unlock on each path because nothing there signals -- `cmacs-gowl-test-dispatch-functions-take-the-lock` refuses a `cmacs_dispatch_gowl_*` body that calls into gowl without one, and `-dispatch-lock-and-unlock-balance` refuses a `return` between a lock and its unlock (this paragraph said they took it before they all did; the guard is what makes it true). `cmacs-gowl-test-config-defuns-take-the-lock`, `-scoped-lock-releases-through-specpdl` and `-scoped-lock-returns-unwind` fail the suite if a new call site skips either half. It is not only the config: since 2026-09 **every DEFUN that reaches the compositor** -- its client and focus lists (`gowl_compositor_get_clients` returns the live list), the seat, the scene, the module set -- takes `cmacs_gowl_lock_scoped()` first, and `cmacs-gowl-test-compositor-defuns-take-the-lock` refuses a new one that does not; sixty of them ran unlocked before. That guard only saw bodies naming `cmacs_gowl_compositor`, so DEFUNs handed a client or monitor (`gowl-set-tags`, `gowl-set-client-alpha`, `gowl-set-mfact`, ...) still ran unlocked and crashed the session in `wlr_scene_output_build_state` (cmacs#2); `cmacs-gowl-test-gowl-object-defuns-take-the-lock` now refuses any DEFUN calling a `gowl_` function without the lock (exempt: tray/gabbrev, which lock themselves, and `cmacs-gowl-tests--lock-free-gowl-calls`). The other direction holds too: gowl itself never registers work on GLib's default context (`g_timeout_add`, `g_idle_add`, `g_unix_fd_add`, ...). Under cmacs that context is pgtk's loop on Emacs's thread, so such a callback runs there without the lock (the frame backoff and the clipboard history read did, 2026-10). `deps/gowl/tests/test-glib-context-guard.sh` refuses it; gowl defers on its `wl_event_loop`. The two exceptions have reasons in the source: `gowl-stop` joins the dispatch thread (a lock across the join is a deadlock), and `gowl-clipboard-get` / `gowl-primary-selection-get` lock the *ask* (`gowl_seat_open_clipboard`, which also flushes) and not the *wait* (`gowl_seat_read_selection_fd`), because the owning client can only answer while the dispatch thread is free. Every cmacs path that moves seat focus behind the compositor's back asks `gowl_compositor_keyboard_is_grabbed()` -- both grabs the focus gate refuses for, a launcher's and an X11 popup's -- never the layer-only query. Since 2026-12: the lock comes before the FIRST gowl call, static helpers included -- `cmacs-gowl-lock-test-no-compositor-reach-before-the-lock` (`test/cmacs/cmacs-gowl-lock-tests.el`) follows them. Main-thread code uses `cmacs_gowl_lock`/`cmacs_gowl_unlock`, never raw `pthread_mutex_*`; the outermost `cmacs_gowl_unlock` from any thread but the dispatch thread wakes it (an eventfd, never closed), so what Emacs's thread queued goes out at once with no hand flush. Scoped locks bind `inhibit-debugger` (a debugger's recursive edit under the lock froze the session; the error still reaches the caller). Echo-area messages go through `cmacs_gowl_unbind_to_and_message`, never under the lock. Lisp's binds and rules are recorded in `cmacs-gowl.c` and put back after every config swap; a new DEFUN that adds either records it too (`cmacs_gowl_lisp_record`). Elisp layouts run under the lock: they must not block, and `gowl-stop` from one (or any locked context) signals.

**Rebuild rules**
- After C source in `cmacs/`: `make -j$(nproc)`.
- **`make -n` is not a dry run here**: make remakes its Makefiles even under `-n` and `-p`,
  so with a newer `configure.ac` it starts `./configure`. Two at once leave a broken
  `config.h`. When several agents share the tree, every `make` takes the build lock.
- **`deps/libregnum` is the only libregnum, here and in every project that uses it.** gsurf, screensavers, lattice, clawtilla and gst take a checkout from `LRG_DIR` (default `../libregnum`) when built with `LRG_BACKEND=1`; never vendor it again (`cmacs-packaging-libregnum-is-vendored-once`). cmacs passes `LRG_BUILD=0`, or they would rebuild its archive without CAD. `make install` also installs it for the system (`lrgldr`, `lrgeditor`, `liblibregnum.so`, ...), which is where Immutablue's comes from: `CMACS_LIBREGNUM_ARGS` in `src/Makefile.in` is the one argument list for build and `install-libregnum`, and `admin/cmacs-libregnum-check.sh` checks the result.
- **A library libregnum probes for itself must also be probed in `configure.ac`** (the loop
  over `luajit python3-embed ... wayland-client`): temacs often links by luck, the
  screensaver renderer does not. `cmacs-packaging-libregnum-probes-are-linked` checks it.
- After `configure.ac`: **`./autogen.sh`**, then `./configure` again. Bare `autoconf` is
  not enough — it regenerates `configure` against a stale `aclocal.m4`, and the result
  fails in a way that points nowhere near the cause: its compile probes report "no" for
  tests that logged `$? = 0`, it decides gcc is clang, and it dies on the year-2038
  check. `autogen.sh` runs the full `autoreconf -fi`.
- **A new subsystem must `git add src/cmacs-<name>-*.c`.** Those are symlinks created by
  `cmacs-symlinks`, they are tracked, and `gl-stamp` lists them as prerequisites — so
  without them a clean build fails with `No rule to make target 'cmacs-<name>-init.c'`,
  which names the file and not the subsystem.
- **Never `DEFSYM` a name another compiled file already `DEFSYM`s.** `DEFSYM` does not
  look a symbol up, it *creates and interns a new one* — so a duplicate name puts two
  distinct symbols with that name in the obarray and `EQ` against the other one then
  fails everywhere, with no warning and a clean build. `DEFSYM (Qcmacs_bg_image, "image")`
  alongside `xdisp.c`'s `Qimage` stopped every `(image ...)` display spec from matching:
  images silently stopped rendering and their raw data appeared as text. Use the existing
  `Q<name>` (they are all global via `globals.h`). The generated `defsym_name[]` table in
  `src/globals.h` is the authoritative list of what this build actually compiles, and
  `test/cmacs/cmacs-defsym-tests.el` fails on any duplicate in it.
- **Never declare a DEFSYM'd symbol as a `static Lisp_Object`.** make-docfile emits it
  into `globals.h` as a macro, so the declaration expands into a syntax error *reported
  in globals.h* — the file that caused it is not mentioned.
- After temacs-linked objects: the pdumper image regenerates automatically.
- **`make` may not relink** after C changes (incomplete deps) — force with
  `rm -f src/temacs && make -j$(nproc)`.
- After Elisp in `lisp/cmacs/`: clean compiled caches — see *Stale Elisp cache* below.

## Build warnings

**A full rebuild produces a known 188 warnings** (as of 2026-08-23, GCC 16).
The build has `--enable-gcc-warnings`, so the bar is zero *new* ones — anything
past this baseline is yours. Before claiming a clean build, get a real inventory:

```bash
touch src/config.h && make -j$(nproc) 2>&1 | grep -oE '\[-W[a-z=-]+\]' | sort | uniq -c | sort -rn
```

**An incremental `make` recompiles almost nothing, so it proves nothing about
warnings.** That is how ~350 of them accumulated unnoticed: every routine build
was a near no-op and looked clean. `touch src/config.h` forces the full pass.

**What is left, and why it is left:**

| Count | Warning | Why it stays |
|-------|---------|--------------|
| 124 | `-Wuseless-cast` | From gnulib's `manywarnings` set, not a cmacs choice. Many are deliberate portability documentation — `(EMACS_INT)` on a `glong`, `(int)` on a `pid_t` for `%d` — that are only useless on LP64. Deleting them is a house-style decision, not a bug fix. |
| 30 | `-Wdouble-promotion` | Same origin. libregnum is float-throughout and promoting to `double` for `printf`/`math.h` is the normal thing. |
| 24 | tail | `-Wmisleading-indentation`, `-Wmissing-prototypes` and `-Wmissing-variable-declarations` in the `--lrg`, dbus and cintrospect files, some unused locals, plus advisory `-Wsuggest-attribute` on DEFUNs that always `xsignal` (a DEFUN's signature is fixed by the macro, so `noreturn` cannot be added). Individually fixable; nothing here is load-bearing. |
| 10 | not ours | 7 upstream Emacs (two deprecated WebKit calls in `xwidget.c`, `-Wmaybe-uninitialized` in `lisp.h`, a generated Wayland protocol file) and 3 in deps (`GGML_TENSOR_SIZE` in `ggml.h`). Fixing these means patching upstream or a submodule. |

If you take on `-Wuseless-cast`, do it as its own commit and check each site rather
than sed-ing them away — some are load-bearing on non-LP64 targets.

**Three invariants that keep the fixed classes fixed:**

- **Third-party `-I` becomes `-isystem`.** `configure.ac` rewrites absolute `-I`
  paths in every `CMACS_*_CFLAGS` just before `AC_OUTPUT`, because pkg-config's
  `-I` does not make a directory a system directory and cmacs's warning set was
  landing on json-glib (80 warnings under GCC 16). Only *absolute* paths are
  rewritten — cmacs's own include paths are `$(srcdir)`-relative and must keep
  warning. A new `PKG_CHECK_MODULES` needs its `CMACS_*_CFLAGS` added to that list.
- **`syms_of_`/`init_` live in exactly one header.** The subsystem's *top-level*
  pair is declared in `src/lisp.h`; per-file `syms_of_cmacs_<sub>_<part>` entry
  points are declared in `cmacs/<sub>/cmacs-<sub>.h`. Declaring either in both
  places is `-Wredundant-decls` in every TU that sees both — that was 98 of them.
- **Dep archives must track their source.** A rule with no prerequisites only
  checks that the archive *exists*, which is how a submodule bump left a stale
  `libwhisper.a` linked against new headers with the build exiting 0. Bundled deps
  use `FORCE` and let their own build system decide incrementality.

## Parallel work: git worktrees + incremental build

To work on a big change while another agent/human keeps the main checkout, use a
**git worktree** and copy the build artifacts in so the first build is **incremental
(seconds–minutes), not a full ~20-minute rebuild**. A full build recompiles all deps
(libregnum/graylib/raylib/…), native-compiles every `.eln`, and re-dumps — copying the
existing objects/archives/`.eln`/pdump avoids all of it.

The build is **in-tree** (`srcdir = .`) and the gcc `-MMD` `.d` files use **relative**
dependency paths (portable across worktrees); only the Makefiles carry `abs_srcdir`/
`abs_builddir`, which a re-`configure` fixes. Recipe (main tree clean + committed first):

```bash
# 1. worktree on a new branch off the current commit (sibling dir)
git worktree add ../cmacs-wt -b my-feature

cd ../cmacs-wt
# 2. submodules must be initialised to commit into deps/* (libregnum, graylib, …)
./admin/cmacs-submodules.sh   # NOT a bare `git submodule update --recursive':
                              # the skips are per-repo config a fresh clone lacks

# 3. overlay the main tree's files+artifacts, preserving mtimes, keeping git metadata.
#    (rsync of tracked sources restores their original — older — mtimes so the copied
#    objects stay newer; --exclude='.git' preserves the worktree's + submodules' git
#    linkage.  On btrfs, the big dep build/ dirs can be `cp --reflink=auto` for speed.)
rsync -aH --exclude='.git' /var/home/zach/source/projects/cmacs/ ./

# 4. regenerate Makefiles/config.status for THIS worktree's abs paths (no object rebuild)
./configure $(cd /var/home/zach/source/projects/cmacs && ./config.status --config | tr '\n' ' ')

# 5. make every build output the newest thing in the tree, so the config.h/Makefile
#    regen in step 4 doesn't trigger a mass rebuild; only files you edit recompile.
find . \( -name '*.o' -o -name '*.a' -o -name '*.eln' -o -name '*.elc' \
         -o -name '*.pdmp' \) -print0 | xargs -0 -r touch
touch src/emacs src/temacs 2>/dev/null

# 6. incremental build + smoke test — a second `make` should be a near no-op
make -j"$(nproc)"
src/emacs --version
```

**Two gotchas** (both handled above): (a) **mtime ordering** — a fresh `worktree add`/
`submodule update` stamps sources at "now," making copied objects look stale → full
rebuild; the source-mtime overlay (step 3) + touch-artifacts-newest (step 5) fix it,
verified by a no-op `make`. (b) **absolute paths** — `config.status`/Makefiles embed the
origin tree's `abs_srcdir`; step 4's re-`configure` re-points them (the relative `.d`
files need no fixing).

Cleanup when done: `git worktree remove ../cmacs-wt` (and delete the branch). The worktree
shares the superproject `.git` object store, so its commits/branches are visible from the
main tree — merge the feature branch there when finished.

## Subsystems

C source `cmacs/<name>/`, Elisp `lisp/cmacs/`, tests `test/cmacs/`, docs
`doc_org/cmacs/*.org` + `doc/cmacs/cmacs.texi`. All Lisp DEFUN names use the `cmacs-` prefix.

| Subsystem | Directory | What it does |
|-----------|-----------|--------------|
| **glib** | `cmacs/glib/` | GMainContext event-loop integration, D-Bus service, safe Lisp eval dispatch |
| **gobject** | `cmacs/gobject/` | GObject ↔ Lisp bridge, GClosure wrappers |
| **gi** | `cmacs/gi/` | GObject Introspection — call any GI-registered library from Elisp `gi-call` takes `Type.function` names, out arguments and enums by name. Libregnum's and Graylib's typelibs are rebuilt WITHOUT a shared library (`admin/cmacs-gi-typelibs.sh`, `src/cmacs-typelibs`), so symbols resolve in the executable; never fix a missing symbol with `LD_LIBRARY_PATH`, which loads a second libregnum. |
| **api** | `cmacs/api/` | Shared C lib (libcmacs-api.so): transport, eval helpers, config API |
| **crispy** | `cmacs/crispy/` | Embedded C-like GObject scripting language |
| **bacon** | `cmacs/bacon/` | Embedded shell (fork-of-self `--bacon` mode, socketpair IPC). The in-process shell (`bacon-eval`) IS the editor process: `exec`, `trap SIGNAL` and `kill $$` are refused there (`cmacs_bacon_protect_host`), and its cwd and umask are kept apart from Emacs's (`cmacs_bacon_enter`/`_leave`); a new entry into the shell uses both. `bacon-start`'s shell is forked for `$( )`, pipelines and jobs, since it has commands of this process: signals are held across that fork and the copy gets default handlers (`cmacs_bacon_fork_child`), or a `kill %1` ran Emacs's own shutdown in it; `emacs --bacon`, once its process has threads, runs them in the `bacon` program, which has to be of the library's version and is installed beside the modules (`cmacs_bacon_name_program`) |
| **gowl** | `cmacs/gowl/` | wlroots-based Wayland compositor — full WM control via DEFUNs. Its **bar** (`deps/gowl/src/barkit` + `deps/gowl/modules/bar`) is a plugin host: left/centre/right regions with a centre anchor, dropdown **panels** a plugin *describes* (the host renders, hit-tests, scrolls and navigates them, so a third-party panel is indistinguishable from a shipped one), and **toasts** on the OVERLAY layer that can name a panel — a notification one click from the thing that resolves it. Plugins are a `GowlBarPluginVTable` of plain C functions wrapped by a proxy, loaded from `~/.config/gowl/bar-plugins/` as `.so` or as `.c` compiled through crispy and cached; the vtable form is the only one that hot-reloads, because a GType cannot be unregistered. Colours are theme *roles* resolved from the session palette — a shipped plugin hard-coding hex is a source-guard failure. **Containment is the invariant to protect**: plugins run in-process, so every entry point runs under `gowl_bar_guard_call` (SIGSEGV/BUS/FPE/ILL/ABRT → unwind, quarantine, toast), and a load that kills the session anyway is caught by the journal at `$XDG_STATE_HOME/gowl/bar-plugins.journal` — without it the next start loads the same plugin and crashes again. `docs/bar.org`. The **floatdesk** module (loaded by cmacs by default, opt-in standalone; Super+w, Super+n, `lisp/cmacs/cmacs-gowl-floatdesk.el`) makes individual workspaces floating desktops -- title bars, minimize, edge snapping, a dock -- and does all of its work in the compositor's `pre-arrange` signal; leaving the mode tiles only windows carrying `GowlClient.mode_floated`, and the mode is the module's own state (`$XDG_STATE_HOME/gowl/floatdesk.yaml`), never read back from the layout registry; `deps/gowl/docs/floatdesk.org`. **Staged windows** (`deps/gowl/src/core/gowl-stage.c`, `lisp/cmacs/cmacs-gowl-stage.el`, agent tools `cmacs-gowl-stage-tools.el`) run in the session on no screen: each gets a headless output from gowl's own headless backend, sized to it and NEVER in the output layout and never a `GowlMonitor` (`on_new_output` passes over it) -- that is what keeps every monitor loop ignorant of it while the window still gets frame callbacks, unlike a hidden tag. A staged window is `isembedded` + on no tag + skipped by `get_focused_client`; dialogs of a staged window are staged; no agent tool presents one (`stage_ready` raises a toast, the person presents), and an agent drives only windows it owns, the owner taken from the brigade caller, never the arguments; `deps/gowl/docs/stage.org`. A program on an agent's desktop runs under **gowl-hop** (`lisp/cmacs/cmacs-brigade-desktop-hop.el`), and `desktop_present` moves it into the session as staged windows that are already ready -- gowl stages every window gowl-hop's pid maps (`gowl-stage-pid` EVERY) until one is presented; an X11 program moves too, through an X display gowl-hop serves with `xwayland-satellite` (started on the first X connection; the package must be installed); `deps/gowl/docs/hop.org`. The opt-in **broadcast** module (multiboxing: keys typed in one window of a team repeated into the others, `lisp/cmacs/cmacs-gowl-broadcast.el`) puts input into background windows through `gowl_compositor_deliver_key()` -- an X11 target needs X focus moved and confirmed with the X server before and after the key, because Xwayland routes by X focus, not by surface; `deps/gowl/docs/broadcast.org`. The opt-in **hotkey** module (AutoHotkey: hotkeys in AHK or gowl notation on keys, buttons and the wheel, remaps, `#HotIf` contexts, modes, double tap/long press, hotstrings handed to gabbrev, timers, event hooks, the Send language; `lisp/cmacs/cmacs-gowl-hotkey.el`, cookbook `etc/cmacs/examples/gowl-hotkey-examples.el`) decides keys in `filter_key` before binds and shortcuts-inhibit; an Elisp hotkey is a `custom` action queued to the main thread, and an Elisp context is evaluated on focus/title change and only its boolean pushed (`hotkey-context-set`), because a key must never wait for Lisp. The manual's cookbook blocks must be the examples file's text (`cmacs-gowl-hotkey-test-docs-in-sync`), and gowl's `docs/hotkey.org` is generated from `hotkey.org.in` (`tests/test-hotkey-docs.sh --write`); `deps/gowl/docs/hotkey.org`. The IPC socket also speaks the **wire protocol** (JSON-RPC 2.0, `deps/gowl/docs/ipc.org`, the `/gowl-msg` skill via `make -C deps/gowl install-skills`); its methods refuse to move `isembedded` windows, because cmacs owns their place. **Tag transitions**: seventeen modules (cube, slide, fade, ..., implode), all loaded here, one picked per switch by `cmacs-gowl-tag-transition` / Super+: (`deps/gowl/docs/transitions.org`); `cmacs-gowl-test-loads-every-tag-transition` fails when gowl ships one this list does not load. **gabbrev** (text expansion, espanso-compatible: `;today` -> the date in any window; `deps/gowl/docs/gabbrev.org`) is in the default set; its config is Elisp (`lisp/cmacs/cmacs-gowl-gabbrev.el`), and Lisp-backed variable types go through libgowl's registry via `gowl-gabbrev-register-type` -- the resolver runs on the compositor thread and only queues a form to the main thread; Lisp answers by request id through `gabbrev-resolve`. Emacs's own frames are deny-filtered by pid (Emacs expands there itself). It also counts uses per match (`$XDG_STATE_HOME/gowl/gabbrev-stats.tsv`), learns repeated phrases opt-in (memory only; `tests/test-gabbrev-guard.sh` refuses disk I/O in the learner and a feed path that skips the deny/terminal/synthetic checks), reloads on inotify, and marks its pastes with `x-kde-passwordManagerHint` (`gowl_seat_set_clipboard_transient()`) -- which the clipboard history AND `gowl-clipboard-watch`'s kill-ring sync skip. Its `text-input` backend borrows a window's text-input-v3 for one edit when no IME runs (`gowl_compositor_commit_text()`). A test child that must keep gabbrev's files out of `$HOME` passes `stats-file`/`learned-file` module settings: Elisp `setenv` changes `process-environment`, not the C environment the module reads **Text fields of other windows**: `cmacs-gowl-textfield.c` reads and replaces the focused window's text over text-input-v3 (clipboard fallback); `cmacs-gowl-edit-field.el` edits it in a floating frame (Super+Ctrl+e) and `cmacs-gowl-ai-field.el` runs a cmacs-ai action on it with no frame (Super+Ctrl+a) through the edit-field's headless sessions -- the answer is written once, never into a window that lost focus, and the deny list plus `cmacs-redact-window` are checked before any text leaves **Bar slots**: Elisp creates and fills bar items (`cmacs-gowl-bar-slot-set`, `lisp/cmacs/cmacs-gowl-bar-slots.el`; the shipped `slot` bar plugin; `bar-slot-*` on the IPC socket): owner-tagged, capped, role colours only, a click reported back as a module event and handled from a timer on the main thread. An LQL watch's `:bar` is its own slot. Calls into gowl made from Emacs's thread no longer flush by hand: the dispatch thread sleeps in epoll and nothing woke it for an event queued from outside (text-input `enter` went out 250 ms late, as `leave`), so the outermost `cmacs_gowl_unlock` now wakes it (see *The gowl lock* above). A virtual keyboard counts for the seat's keyboard capability; `force-seat-keyboard` / `GOWL_SEAT_KEYBOARD=always` forces it for a headless session. Nothing on a startup timer may block: the bar assistant's model listing runs in child processes | Tell windows apart by the `id` of `gowl-client-info`, never by `eq` (every DEFUN returns a new wrapper) or by pid (a browser has one for all its windows). |
| **podomation** | `cmacs/podomation/` | Event-driven automation engine — DSL + REPL |
| **libreclaw** | `cmacs/libreclaw/` | Chat gateway: **embedded** (in-proc LcApp, shared PodEngine) + **remote** (dial-out bridge that tunnels cmacs's MCP server to a remote agent) |
| **ai-brigade** | `cmacs/ai-brigade/` + `lisp/cmacs/` | The AI **fabric**: the layer other subsystems and user config lay on top of for AI capability, agent orchestration, and memory. Primary deliverable is the *extension surface* — one `cmacs-brigade-deftool` form in `init.el` publishes a capability to in-process HTTP agents, CLI agents (claude-code/opencode) over an `emacs --mcp-relay` MCP bridge that talks to a per-agent **scoped socket** (`cmacs-brigade-scope-open`, the allowlist enforced server-side by the C gate; the relay is defence in depth and filters resources/prompts too), **and** external MCP clients. Every string an RPC surface splices into generated Lisp goes through `cmacs_dispatch_lisp_escape` (never `g_strescape`, whose octal escapes the reader turns into raw bytes), and the expression is `read` inside the condition-case. Public registries for tools/agents/workers/isolation/memory-sources/deliverables/panels; shipped features use the same API (no private back doors). Also: flat mmap'd fp16 memory index over the notes repo (runtime F16C dispatch + scalar fallback), org-file-as-plan model (C owns runtime, org owns intent), dashboard, GenMail, deliverable generators. Requires `--with-cmacs-ai`; libreclaw optional. In the default flag set **The capability table** is in core, not here: the registry's C mirror is `cmacs/core/cmacs-tool-registry.c` and the MCP publisher runs in every build with MCP, so the table needs no AI subsystem. `cmacs-capability-migrated-families` names the `cmacs-<family>-tools.el` files; 257 of 284 MCP tools are registry tools and their C twins are DELETED. What remains in `cmacs/mcp/` is the deliberate 28 (privileged, C introspection, image results), and no registry tool may take one of those names. Wire compatibility is held by `test/cmacs/data/mcp-wire-schema.json`, frozen from the C before it went: every family's ERT guard compares the registry against it, and a tool is added to that file deliberately. A family that fails to load is announced, never silent (`cmacs-capability-doctor`, the `capability_doctor` tool, a NOTICE in the MCP `instructions`), because there is no C behind it any more. Parameters may be `array`/`object`; a handler gets a list or an alist. D-Bus: 188 of 316 methods are rows of `cmacs/dbus/cmacs-dbus-forward-table.h` (same names and signatures; a `LEGACY` row keeps a destructive method's historical reach). `emacsctl`: 110 verbs are rows of `cmacs/emacsctl/ctl-cmd-alias.c` with the old D-Bus method as fallback; a verb that is neither an alias nor in `kept_verbs` fails `test-ctl`. The privileged set (`cmacs-brigade-allowlist.c`) compares names with `.` and `_` folded -- the C-patching tools are published dotted. A tool body never blocks -- under `--gowl` it runs on the compositor thread. **Undo**: every destructive tool declares `:undo` -- an inverse that captures state BEFORE the handler runs, or `irreversible` with a reason -- and a test refuses a destructive tool with no decision. The action log (`lisp/cmacs/cmacs-brigade-undo*.el`) is in memory only; an undo refuses when the world no longer matches what the action left (the user edited it since) unless forced by the user; an agent can undo only its own actions. Super+Ctrl+z, `M-x cmacs-brigade-actions`. Worktree teardown keeps the tree and its branch when they hold uncommitted changes or commits of their own; an in-process agent is given a destructive tool only when its definition names it, never through `*` or a group. |
| **ai** | `cmacs/ai/` | Coding-agent surface over `ai-glib`: 13 providers (incl. `codex-cli` and `openai-compatible`; CLI sessions fork (`cmacs-ai-chat-fork`, harness `C-c C-f`, ai-glib `fork-session`: claude-code/opencode only), take `cmacs-ai-cli-turn-suffix`, and with `cmacs-ai-cli-cgroup` run in a cgroup v2 of their own that a cancel kills whole -- a failed cgroup is a `*Messages*` line, never a broken turn; user-named servers live in `cmacs-ai-openai-compatible-endpoints` and are providers in every sense — one symbol→type table in `cmacs-ai-config.c`, shared by client/stream/harness, because three copies is how a new provider worked in a chat and not in `prompt-sync`), streaming chat org buffers, region cmds, FIM completion, voice loop, MCP tool bridge, generic tools-capable one-shot calls (`cmacs-ai-call` / C `cmacs-ai--call`, also on D-Bus `Ai.Call` / `emacsctl ai call` / MCP `ai_call`) (`deps/ai-glib`, shared with libreclaw). `lisp/cmacs/cmacs-ai-view.el` is the shared "what is on the user's screen" layer — visible buffers minus the AI surfaces — used by the chat system prompt, both libreclaw send paths, and the `current_view` MCP tool; it is a hint plus an inventory, never the buffer text, because a tool-capable model fetches what it needs. `cmacs-ai-output.el` keeps its session past `finish` so every action routed through `cmacs-ai-textops-stream` gets follow-ups (`C-c C-c`) and promote-to-chat (`C-c C-p`); its answer is sealed with a `read-only` TEXT PROPERTY, not a `before-change-functions` guard — Emacs clears that hook when a function on it signals, so a guard protects a buffer exactly once. The same seal now protects `cmacs-ai-chat` and `cmacs-libreclaw` transcripts (`--seal-history`, applied at turn boundaries, guard re-armed each time), and `cmacs-ai-harness--read-only-props` gained `front-sticky` — `rear-nonsticky` alone permits insertion in the MIDDLE of a read-only run **Media jobs** (`cmacs/ai/cmacs-ai-media.c`, `lisp/cmacs/cmacs-ai-media{,-tools}.el`, `doc_org/cmacs/cmacs-ai-media.org`): ComfyUI, ACE-Step (music, ai-glib 0.18 `AiAcestepClient`; local like ComfyUI, so `service_charges()` is false and the same submit asks it for no token -- ai-glib's compose/render helpers are deliberately not exposed, they would be a second submit path), Higgsfield, Meshy, PixelLab. THE SPEND GATE IS IN C and is the thing to protect: `cmacs-ai-media--submit` refuses a service that charges without a one-time token, and only `--approve` makes one -- asking in words built in C, refusing in batch / `inhibit-interaction` / keyboard macros / outside `cmacs-ai-media-approve` and, whatever Lisp binds, from an RPC, a GLib callback, a timer or a Lisp thread, bound to a SHA-256 of the whole request, refusing params that would override the shown model/prompt; one job = one charge (Meshy text-to-3d asks for the shape alone unless the params mention the texture, and `R` asks for the texture as a new `retexture` job); sending is claimed with an O_EXCL file. Unknown price = paid. Never auto-resubmit: a lost answer is state `unknown` for good. Never add a second path that submits, and never test against a real service (loopback server + a child Emacs on a pty). A harness's HTTP provider sits behind `CmacsAiRelay`, which runs a reply's tools off Emacs's thread before ai-glib's loop does; every new C tool callback calls `cmacs_ai_tool_use_get_answer` first, and every new executor `cmacs_ai_tools_apply_enabled` and `cmacs_ai_tools_watch_approval`. |
| **org-ex** | `cmacs/org-ex/` | Interactive widget embedding for Org (liborgex-1.0.a); includes cmacs-ink |
| **mcp** | `cmacs/mcp/` | MCP server over Unix socket — AI-native runtime introspection & control |
| **gsurf** | `cmacs/gsurf/` | Embedded web browser (gsurf, a GObject `surf` port) as live WebKitGTK buffers; caret mode + gsurf-lite (eww-style). Two render backends, runtime-selected by frame type: GTK3/WebKitGTK widget embed (pgtk), and a GTK-free libregnum backend for `emacs --lrg` (offscreen WebKit → GrlTexture composited by lrgterm; `--with-cmacs-gsurf-lrg`). gsurf 0.5 control surface in `cmacs-gsurf-control.c` + `lisp/cmacs/cmacs-gsurf-control.el` (page input, cookies/proxy, containers, opener tree, actions, input modes; MCP/D-Bus/emacsctl): injected input lends the page keyboard focus for the one call (GTK3 delivers a synthetic key to whichever widget has focus, i.e. Emacs), and container views get their own WebKitWebContext, so downloads are connected per session. GIR is `Gsurf-0.7`. **The secret hold is the invariant to protect** (gsurf 0.7): once a secret is typed into a page, every cmacs read of it -- `cmacs-gsurf-run-javascript(-async)`, `-snapshot`, `-print-to-pdf`, `-export-page`, `-frames`, `-run-javascript-in-frame`, and so every tool, D-Bus method and verb on them -- refuses with one fixed message until the page navigates; the gate is `cmacs_gsurf_require_no_secret` in the C primitive, a late async answer is dropped too, and `cmacs-gsurf-secret-hold-gate-on-every-read` refuses a read DEFUN without it. Under a hold `cmacs-gsurf-send-key` sends typing and movement only: chords and shift+movement, which can put page text on a clipboard, are refused. `M-x cmacs-gsurf-fill-secret` (auth-source by the page's host) is HUMAN ONLY: refused in C under any RPC, GLib callback, Lisp thread or timer, and there is deliberately no MCP tool, D-Bus method or emacsctl verb for it (a test fails if one appears). Frames (`gsurf_frames`, a `frame` = id or site, never URI text), export (`gsurf_export`, never replaces a file), per-site zoom (`cmacs-gsurf-remember-zoom`): `lisp/cmacs/cmacs-gsurf-page.el`. Off by default Title and URI are refused under the hold too; `cmacs-gsurf-known-uri` gives the address from before it. An address is offered to the gsurf modules (which can run Elisp) only from the user's own prompt, never from `load_uri`. Per-site settings (`cmacs-gsurf-sites`) need gsurf's store, which an embedder must make itself (`cmacs-gsurf--site-settings-open`): without it `sites:` is ignored in silence. **WebKit ABORTS the process when its sandbox cannot start** (bubblewrap refused, or the directory of the `DBUS_SESSION_BUS_ADDRESS` socket missing or `/`, which a test's `/nonexistent` bus is). gsurf probes first (`gsurf_web_process_sandbox_can_start`) in `gsurf_webkit_content_attach_context`; a context made here must go through it. A read-only root (ostree) is no obstacle. |
| **print** | `cmacs/print/` | "Print to cmacs" CUPS virtual printer → annotatable org docs |
| **video** | `cmacs/video/` | GStreamer video overlay (playbin3 → BGRA appsink → Cairo blit). Compositor-agnostic |
| **audio** | `cmacs/audio/` | GStreamer audio capture/playback; `#+BEGIN_AUDIO` waveform |
| **whisper** | `cmacs/whisper/` | Offline STT (whisper.cpp) + live dictation (`C-c v d`) + streaming Silero VAD; drives the always-on duplex voice loop (`cmacs-voice-loop-mode`, `C-c v l`, `lisp/cmacs/cmacs-voice-loop.el`: configurable wake phrase, partials, barge-in). Overlapping jobs on one model each get a private `whisper_state` |
| **piper** | `cmacs/piper/` | Offline TTS (Piper subprocess) — `C-c v s` |
| **sherpa** | `cmacs/sherpa/` + `lisp/cmacs/cmacs-speech*.el` | sherpa-onnx speech engine (`deps/sherpa-onnx`, static, on the **system** onnxruntime -- never sherpa's downloaded one) beside whisper and piper, not instead of them. Kinds: `asr`, `stream-asr`/`stream` (partials + endpoints), `kws`/`kws-stream` (wake words), `vad`, `tts` (chunks streamed, cancellable), `diarize`, `speaker`, `punct`, `lid`, `tag`, `denoise`, `separate`. **TU split**: the engine files include `c-api.h` and never `lisp.h`; `-defuns.c` the reverse; they meet through strings, GBytes, integer handles and GVariant results (converted to whisper-shaped alists on the main thread). Each handle has its own one-thread pool (ordered ops) and every op takes the ROOT handle's lock (two streams never decode one recognizer at once); results arrive on the cmacs GLib context. Config is a plist whose keys are sherpa struct paths -- the plist->struct tables are **generated** from `c-api.h` at build time (`admin/cmacs-sherpa-gen-config.sh`), so a renamed field is a compile error, not an ignored key. sherpa's FetchContent deps are pre-staged by `admin/cmacs-sherpa-thirdparty.sh` so cmake never hits the network. In the default flag set; skipped with a NOTICE without onnxruntime-devel |
| **cintrospect** | `cmacs/cintrospect/` | Runtime C self-introspection (DWARF + libgccjit JIT). Default-on |
| **cpatch** | `cmacs/cpatch/` | Runtime C hot-patching (Lisp_Subr swap + detours). Off by default |
| **libregnum** | `cmacs/libregnum/` | raylib game engine as embedded 3D scene buffers (project tree, gobject graph, mind map). Also hosts libregnum's whole editor application, **lrgeditor** (`M-x cmacs-lrgeditor`, `lisp/cmacs/cmacs-lrgeditor.el`): an `LrgEditorApp` driven frame by frame in a view (`cmacs-libregnum-lrgeditor.c` sees libregnum, `-lrgeditor-defuns.c` sees lisp.h; the render context's app branch runs `process_frame` OUTSIDE the FBO bracket and `lrg_canvas_render` inside it). Mouse goes in from C (`cmacs-libregnum-input.c`, with a grab), keys through a default-binding keymap with `C-\` for Emacs. It serves libregnum's editor protocol (lrgeditorctl, libregnum.el), with its sources created under cmacs's GLib context pushed as thread-default so a synchronous request from this Emacs is answered. The shell's `LrgEditor` is the render context's `editor`, so the `cmacs-libregnum-editor-*` DEFUNs and `lrgeditor_*` MCP tools (old `lrg_editor_*` names aliased) edit the same document. Off by default **lrgeditor safety**: the host calls `lrg_editor_app_set_hosted`, so New/Open/Quit ask about unsaved work, and killing the buffer or Emacs asks once by name (an RPC or batch gets an error instead). The protocol's `generate.start` is replaced by a refusal in C, `mock` included, because it could reach a paid service around the spend gate; keep it so. Agents get `lrgeditor_query` / `lrgeditor_request` over an allowlist that refuses anything unlisted. What works for a while (`substance.test`) goes through `lrgeditor_bench` and `cmacs-lrgeditor--dispatch-async` only: the synchronous dispatch would do all of it on the compositor's thread. `lrgeditor_action` has an allowlist of its own (`cmacs-libregnum-tools-actions`); the panel editor asks about unsaved work by the shell's rules. |
| **emacsctl** | `cmacs/emacsctl/` | kubectl-style CLI (`emacsctl`/`cmacsctl`) over the D-Bus surface — instances, eval (elisp/crispy/bacon/eshell), REPL, watch/logs, contexts, ssh tunnelling. Standalone binary at `src/emacsctl`, links no Emacs objects |
| **gnuseye** | `cmacs/gnuseye/` | "GNU's Eye": live planetary situational-awareness globe (satellites/aircraft/vessels/weather/solar-system) rendered through libregnum; data layers defined in Elisp. In the default flag set (`just bootstrap`/Containerfile) The globe and body shaders compute latitude and longitude **per pixel from the model-space position**, so any equirectangular picture lines up with no resampling; weather is a second premultiplied map, never written into the imagery. Maps (`cmacs-gnuseye-maps.el`: Solar System Scope, CC BY 4.0, the credit in the legend and inspector must stay) are fetched only when the globe is opened, decoded on a worker thread and uploaded in slices. There is no frame clock: whatever changes the picture asks for a redraw. |
| **roamgraph** | `cmacs/roamgraph/` + `lisp/cmacs/` | Native org-roam knowledge-graph visualiser, the in-editor `org-roam-ui` replacement. `M-x cmacs-roamgraph` (2D) / `-3d`. Force-directed layout (Fruchterman–Reingold + Barnes–Hut) in a **pure-C** TU class (no `lisp.h`, no `<libregnum.h>`) so the solver is headless-testable; scene half is the only TU seeing libregnum. Data is Elisp-owned: reads `org-roam.db` directly via Emacs's builtin SQLite (**no `org-roam` package dependency**; values are emacsql-prin1'd and must be unwrapped; only `type = '"id"'` links become edges), with a native `:ID:`/`[[id:]]` C scanner fallback and optional ai-brigade similarity edges. Two navigation tiers: `hjkl` spatial (screen-space cone), `[`/`]`/`<`/`>` link-topological over a breadcrumb trail. All Lisp state keys on the org-roam UUID (scene node ids churn on rebuild). Requires `--with-cmacs-libregnum`; in the default flag set |
| **secondbrain** | `cmacs/secondbrain/` + `lisp/cmacs/` | The **ARMS** second-brain visualiser: an agentic workspace as four concentric rings (Applications / Routines / Memory / Skills) around a centre. Sibling of roamgraph, not a mode of it — either builds without the other; both link `cmacs/graphcore/` (the shared store, solver, closed-form layouts, tweening and hierarchical collapse), so an engine improvement lands in both. Data is an Elisp **source registry** (a ring member is a registration, not a patch); ships providers for the Claude workspace *and* cmacs-native equivalents, and a failing source costs one ring member rather than the map. Memory is **PARA**-grouped via `lisp/cmacs/cmacs-para.el` (also shared with roamgraph, and the fix for the `~/org` vs `~/Documents/notes` root disagreement that made PARA colouring silently inert). Departments arrive collapsed and expand animated — 35k files cannot be 35k spheres. Search is three tiers cheapest-first (substring → embeddings → `sim` edges, which finally give roamgraph's long-unused edge kind a caller). `M-x cmacs-secondbrain` / `-3d`. **Ingest** (`lisp/cmacs/cmacs-secondbrain-ingest*.el`, the port of the `sbi` shell script): any file/URL/media/mail/text → one Org roam node (`:ID:`, header keywords, AI summary, content, `* See also` by similarity, `00_index.org` bullet), placed by explicit PARA, or by the model against the REAL tree with filesystem validation and an inbox fallback. Every stage async (sentinels/callbacks/streams) because D-Bus+MCP dispatch on the compositor thread; default model `claude-code`/`sonnet` run in a project-free cwd with `--exclude-dynamic-system-prompt-sections` (a CLI started in the repo answers as a coding agent; `--bare` would help but also skips the login). Surfaces: `emacsctl sb` (aliases `second-brain`/`secondbrain`), `org.cmacs.Editor1.SecondBrain`, `secondbrain_ingest*` MCP tools, brigade tools, `/ingest` + `C-c C-b` in cmacs-ai chat (`cmacs-ai-ingest.el`, via `cmacs-ai-chat-slash-command-functions`), a drop folder (`file-notify` watch mode + a generated podomation `inotify` rule, which names the folder and never a file: a file name is hostile input), in-place Markdown migration (`-migrate.el`, plans by default), and incremental brigade re-index after each note (`cmacs-brigade-memory-update-files` over `cmacs-brigade-index-writer-copy`). In the default flag set Drawn by `cmacs-libregnum-gfx.h` (included only by `cmacs-libregnum-render.c`): instanced lit nodes, links that write no depth, 4x MSAA resolved BEFORE the one final label pass, and a frame that is opaque (alpha 1), since the picture is painted over the Emacs frame as ARGB. |
| **office** | `cmacs/office/` | Native OOXML + OpenDocument: `.docx`/`.xlsx`/`.pptx` + `.odt`/`.ods`/`.odp` as structured editable packages (all six are zip-of-XML — OPC vs ODF package). Factors into one container + three document models + six thin codecs, so a 7th format is one codec. **The shadow-package invariant is the thing to protect**: every part of the original is kept, only mutated parts are rewritten, so unparsed features (SmartArt, macros, OLE, charts, signatures) survive edits untouched — that is what makes partial schema coverage safe. libzip specifically, because it copies untouched members through *without re-deflating* (same bytes, same CRC, same method — verified by the round-trip ERT gate over all six formats). Deferred writes: a save with nothing queued is a no-op, so byte-identity is structural. ODF `mimetype` is refused for rewrite (would move it last + deflate it). Part names validated against traversal; inflated-size caps bound zip bombs (these arrive as mail attachments). TU split: `-zip.c` sees no `lisp.h`, `-defuns.c` never sees `zip.h`; handles are integers, never `Lisp_Object` in GLib memory. Needs `libzip` + `libxml2`; LibreOffice optional/never authoritative, found via PATH **or flatpak** (`--command=libreoffice`, *not* `soffice`). In the default flag set |
| **lrgscript** | `cmacs/lrgscript/` | Emacs Lisp as a first-class libregnum scripting language — *only* in cmacs. An `LrgScripting` subclass (`CmacsLrgScriptingElisp`) routes load/call/get/set into the live Elisp VM via the `cmacs-eval-dispatch` `waiting_for_input` guard; registered with libregnum's scripting manager (`LRG_SCRIPT_LANGUAGE_ELISP`) through a generic runtime hook, so libregnum ships **no** elisp runtime. Node scripts (`lrg-script-start/update/detach`), plus a full game-authoring layer (`CmacsLrgScriptGame : LrgGameTemplate` + declarative scene DSL) so a complete game can be written from `init.el`. `cmacs-lrgscript-*` DEFUNs; headless-testable. In the default flag set; requires `--with-cmacs-libregnum` + `--with-cmacs-glib` Drawing goes through GI by its real names (`Color.new`, `input_is_key_down`), and `cmacs-lrgscript-play :level "x.rlevel"` hosts an `LrgWorld3D` (quality `low` by default; a child process bakes assets first; a heavy level still stalls the main thread for seconds once). |
| **lrgterm** | `cmacs/lrgterm/` | `output_lrg`: independent libregnum/raylib **Emacs display backend** (peer to tty/pgtk) that renders the whole UI via libregnum. Opt-in `emacs --lrg[=SPEC]`: 2d (flat) and 3d (frame/windows as textured panels in a real-time scene — `--lrg=3d:per-window:workshop`, runtime-switchable arrangements/environments + camera via `C-c 3`); 3dvr reserved. Reuses Emacs FreeType/HarfBuzz for text via a GPU glyph-atlas. Off by default Input methods and clipboard pictures come from libregnum (`LrgInputMethod`'s widget-free mode, `LrgClipboardReader`; `cmacs-lrg-input.el`): the method is off in Evil command states, read-only buffers, passwords and mid key sequence, and GLFW's blocking clipboard read is never used on Wayland. `lisp/term/lrg-win.el` is preloaded: recompile it after an edit, never delete its `.elc`, or the dump fails. |
| **lrgvr** | `cmacs/lrgterm/cmacs-lrgvr.c` + `lisp/cmacs/cmacs-lrg-vr.el` | `emacs --lrg=3dvr`: the lrg 3D scene in an OpenXR headset (SteamVR incl. Steam Frame, Monado). A *presentation mode* of the 3D frame, not a backend: redisplay still refreshes panel textures; libregnum's `LrgOpenXRService` (`deps/libregnum/src/vr/`, `OPENXR=1`) binds to raylib's current GL context (GLX/EGL) and `Lrg3DSurface` draws them once per eye. **`xrWaitFrame` runs on the service's own thread** and wakes `pselect` through an eventfd (a keyboard wait descriptor), so frame pacing never blocks the editor -- never call the blocking `begin_frame` path from Emacs's thread. Controllers become ordinary mouse/wheel/F25-F30 events (translated to `<vr-...>` in Lisp). **Tracked hands** (OpenXR `XR_EXT_hand_tracking`, `XR_FB_hand_tracking_aim` when offered, joints located on the frame-wait thread) take over the laser of a controller that is put down: the pinch is classified in C at frame rate by the pure `vr_gesture_step` (tap = click, hold = drag, move = scroll, empty-space move = world pull, two-hand stretch = world scale) and only discrete gestures reach Lisp as `<vr-hand-...>` (flick keys in the alt/hyper/super banks); `cmacs-lrg-vr--simulate-hand-gestures` runs the classifier in ERT. Camera-based hand tracking (onnxruntime) is future work. In a distrobox, `/opt/steamvr` must be linked from `/run/host` (`just distrobox` does it); `just steam-vr-shortcut` adds *Emacs VR* to Steam. In the default flag set |
| **screensaver** | `cmacs/screensaver/` | Renders `deps/screensavers` libregnum game-modules (17 of them: blackhole/nebula/aurora/galaxy/wormhole/…) as animated **gowl wallpaper**, **lock-screen background**, **libregnum scene background** (the `TEXTURE` sink: frames are *pulled* by an in-process consumer instead of pushed to gowl, so it needs no compositor — libregnum takes a generic `CmacsLibregnumFrameSource` fn-ptr and the coupling lives here, in the optional subsystem) (`gowl-lock` integration), or **in-buffer** playback. Wallpaper/lock render **out-of-process** (`cmacs-screensaver-render`, its own GL context — no main-thread lag, no EGL/GLX conflict; a *process* not a thread because raylib's GL context is shared): control over a SEQPACKET-JSON socketpair, frames over a sealed-memfd seqlock ring (`SCM_RIGHTS`), supervised (crash-restart/backoff/watchdog/PDEATHSIG). Emacs pushes raw ARGB8888 frames into gowl's frame-sink — **gowl never links libregnum** (guard-tested; child links no Emacs objects). Named configs + picker + status/restart/pause/resume/set-fps on all surfaces; off by default In power saver the renderer freezes on its last picture (`cmacs-gowl-power-hold-functions`, `cmacs-screensaver-pause-in-power-saver`); one started then draws for 3 s first. |
| **imgedit** | `cmacs/imgedit/` | 2D image / sprite editor on libregnum's `LrgImageDocument`/`LrgImageLayer` (CPU layer compositor: opacity, blend modes, offset, undo). DEFUN model layer (`cmacs-imgedit-*`, handle-based, MCP/headless-driveable) + `cmacs-imgedit-mode` (native-image display + mouse painting; a right-click menu built from the layer/pixel under the pointer, on GTK, `--lrg` and the keyboard, extended through `cmacs-imgedit-context-menu-functions` via the shared `cmacs-media-menu.el`; in-engine GL viewport is a planned follow-on). Off by default (`--with-cmacs-imgedit`; needs libregnum) Resize, crop, rotate, flip and layer changes push a whole-DOCUMENT undo step (`lrg_image_document_push_document_undo`), bounded by `cmacs-imgedit-undo-memory`. `cmacs-imgedit-clean-up-file` / `imgedit_clean_up` turn fake pixel art into a true-resolution sprite in a NEW file, and write nothing when no pixel grid is found. |
| **vidstudio** | `cmacs/vidstudio/` | Video editor on libregnum's Reel system (each track = an `LrgReelTransitionSeries` of clip segments). DEFUN model layer (`cmacs-vidstudio-*`: tracks/clips/transitions/effects/split/trim/move/ripple, CPU render, ffmpeg export) + `cmacs-vidstudio-mode` (native-image preview + playhead/transport; a right-click menu for the clip/track/empty space under the pointer, extended through `cmacs-vidstudio-context-menu-functions`; in-engine timeline strip is a planned follow-on). ffmpeg-binary backed; the `LrgVideoPlayer` libav backend (`FFMPEG=1`) gives smooth scrub. Off by default (`--with-cmacs-vidstudio`; needs libregnum) |
| **transcode** | `lisp/cmacs/` | Native batch video/audio transcoder mirroring the `compress_video`/`compress_audio` scripts. Pure-Elisp (no C): spawns ffmpeg in a podman/docker `linuxserver/ffmpeg` container (guaranteed codec set) or a host ffmpeg, managing an Emacs bounded parallel pool itself (no GNU parallel). Interactive queue buffer (`cmacs-transcode-mode`: add files, tune codec/CRF/format/hwaccel/parallel, process-missing/existing) with a live status timer; all knobs are `defcustom`s. Full fidelity incl. VAAPI/Vulkan hwaccel + colour-metadata preservation. Off by default (`--with-cmacs-transcode`) |
| **transcribe** | `lisp/cmacs/` | Native batch speech-to-text sibling of transcode. Pure-Elisp (no C of its own): per file it converts to a transient 16 kHz-mono WAV via `cmacs-transcode`'s ffmpeg backend (the embedded whisper reader only accepts that PCM WAV — it can't decode mp3/ogg/mp4), runs `cmacs-whisper` STT, writes `<input>.txt` (+ optional `.srt`/`.vtt`/timestamped), and optionally summarizes via `cmacs-ai` (async `cmacs-ai-chat-stream`) into a `.org` whose last section is the full transcript. Same bounded parallel pool + queue buffer (`cmacs-transcribe-mode`) as transcode; per-STT CPU-core count is tunable (`cmacs-transcribe-threads`, default 4). Two abnormal hooks (`cmacs-transcribe-after-transcription-functions`/`-after-summary-functions`) fire a rich INFO plist for DB/notes integration. Off by default (`--with-cmacs-transcribe`; needs whisper + a transcode backend) **Live**: `cmacs-transcribe-realtime.el` (`C-c v t`) transcribes several devices at once, an output through its monitor, into a buffer (`doc_org/cmacs/transcribe/realtime.org`). Only a person starts or resumes it (`cmacs-audio--asked-from-aside-p`; no tool, D-Bus method or verb, and none may be added); what it hears raises no speech events, because they drive automation and the words are other people's; captures are taps in `cmacs-voice.el`, nowhere else; a source without data is padded to the session clock, so every source, the transcript and the .ogg share one time axis; words that are not final live in an overlay only; the raw spool is deleted only after the .ogg was made. |
| **journal** | `lisp/cmacs/cmacs-journal*.el` + `cmacs/glib/cmacs-yaml.c` | Local, text-only **activity journal**: spans (not samples) of the focused gowl window, the selected buffer, gsurf URLs and finished brigade runs, as JSON Lines per day under `$XDG_STATE_HOME/cmacs/journal` (0700/0600). `cmacs-journal-mode` is OFF by default — building it in records nothing. **Three invariants**: (1) hook functions are O(1), never signal, never do I/O — they run on the gowl hooks, so they build a plist and return; the project lookup (`project-current` stats the disk) and every write happen in timers, never for a Tramp directory; (2) **filters run before the open span**, so excluded text never reaches the queue, the files, the LQL source or an agent — every rule is matched against the ORIGINAL event (a `drop` cannot blind another rule's `exclude`), and nothing ever records which rule matched; (3) **fail closed** — a filter file that exists but does not parse, or holds an unknown key/action/field/regexp, leaves no rule set and the journal records nothing until it is fixed (a missing file is fine; a present file with no `cmacs-yaml-parse-file` in the binary is a failure, not an empty rule set). Rules come from `cmacs-journal-default-filters`, `cmacs-journal-filters` (Elisp, Emacs regexps) and `cmacs-journal-filter-files` (YAML, Perl-style regexps translated, untranslatable = error), the last meant to live outside a tracked dotfiles repo. Actions: `exclude`, `drop`, `replace`, `hash` (keyed by a per-install secret beside the journal). `cmacs-yaml-parse-file` is a generic primitive (YAML file -> JSON text, yaml-glib + json-glib) gated on `HAVE_CMACS_YAML` because yaml-glib reaches the link only inside libbacon. LQL source `activity`; agents get no rows unless `cmacs-journal-expose-to-agents` — told apart by an around advice on `cmacs-brigade-call-tool` plus the RPC dispatch's `inhibit-interaction`, and that answer is part of the snapshot cache key. Pure Elisp otherwise; in the default flag set Checkpoints (`cmacs-journal-checkpoint.el`, its own opt-in mode, timer-driven) are `checkpoint` events in the same day files with every entry filtered individually, so forget/retention/the agent gate apply; `cmacs-journal-restore.el` ("put me back where I was") shows a plan first and is human-only: no tool, refuses an agent context. `cmacs-journal-daily.el` writes the day's Org note into the PARA dailies: facts with no model, re-filtered under TODAY's rules, owning one subtree (`CMACS_JOURNAL_DAILY`) of an existing file and nothing else; the model summary is off and local-only by default; human-only. Time groups by named context (`cmacs-journal-attribute-contexts`). A gsurf page under a secret hold is judged by its address from before the hold; with none known it is excluded. |
| **redact** | `lisp/cmacs/cmacs-redact.el` | The journal's rule set as the ONE policy for every model-facing surface: `cmacs-redact-window`/`-buffer-p`/`-url`/`-text`/`-event`. Acts for brigade tool calls, RPC dispatch (`inhibit-interaction`) and `cmacs-redact-as-model`; a no-op for the user's own commands. **Fails closed** (rules not ready = excluded / withheld) and never says which rule matched. Covered: `cmacs-ai-view`, MCP resources, the migrated tool families, image captures (refused while an excluded window is visible), and Lisp-defined LQL sources at the snapshot (`cmacs-lql-define-source`'s REDACTION roles; redacted and unredacted snapshots never share a cache key). NOT covered: LQL engine sources (files, git, exec, SQL), brigade memory search, the privileged tools, C fallback handlers. A new surface that shows a model what is on screen calls these; a new LQL source declares column roles. Pure Elisp; `doc_org/cmacs/cmacs-redact.org` has the coverage table Sensitive VARIABLES (the rule set itself, keys, anything named like a secret: `cmacs-redact-sensitive-variable-p`) are refused to a model with one fixed sentence by every tool and D-Bus method that prints a variable. A caller reached from the user's own key that composes text for a model must bind `cmacs-redact--as-model` (or use `cmacs-redact-as-model`): without it the functions are no-ops and the check answers "shown" for everything (the AI-field shipped that way; the rig caught it) The AI field and gabbrev's `;reword`/`;fix` ask it as well. |
| **context** | `lisp/cmacs/cmacs-context*.el` | Named arrangements you switch between (Super+Ctrl+c): a context is a checkpoint-format snapshot plus a declaration (`cmacs-context-define`), executed by the journal-restore executor (`cmacs-journal-restore-plan-from-snapshot` / `-execute-plan`) -- not a second implementation. A switch only ADDS and ARRANGES, never closes another application's window; it is async and a second switch cancels the first. Saved state is JSON under `$XDG_STATE_HOME/cmacs/contexts` and always passes the journal's filters (fails closed). Works without the journal recording and without a compositor (buffers + window tree). Agents switch only through `context_switch`, which asks `context_switch` returns at once and the person confirms the plan buffer. |
| **rig** | `test/cmacs/cmacs-rig*.el` | The end-to-end test session: a CHILD `cmacs --gowl` on the headless backend with its own runtime dir, HOME, XDG dirs and D-Bus, driven over its real MCP socket and private bus, with a raw text-input-v3 client (`cmacs-rig-field.c`, built at run time). `just test-rig [SELECTOR] [SHOTS]`; out of `check-cmacs` (the tests skip without `CMACS_RIG=1`). **Never the live session**: `cmacs-rig--assert-private` refuses before start, the environment is a whitelist with explicit unsets (Emacs otherwise re-injects `DISPLAY`), kills are by PID and only for a process whose environ names the rig's runtime dir. It exists because unit tests that stub the C or call a handler directly passed while the wire path was broken four different ways; a feature reachable over MCP, D-Bus or a gowl key gets a rig case. `cmacs-rig-test-startup-never-stalls` fails if the main thread stalls in a session's first 30 s |
| **calculator** | `cmacs/calculator/` + `lisp/cmacs/` | Calculator: desktop, financial (loans/amortization/bonds/Black-Scholes+greeks/tax), physics, relativity, CAS. Engine is **Elisp wrapping GNU Calc** (ships with Emacs) — never edit `lisp/calc/`; the wrapper corrects Calc's defaults, which are wrong for a desktop calculator (`2/3*4`→2/(3·4); degrees; bad input returned *unevaluated* not signalled) via `calc-eval`'s mode-list form + `evalv` + a validation walker. Calculators are `defmath`, so they compose in any expression. C half is small: libregnum GPU charts (a `chart_mode` branch in `cmacs-libregnum-render.c`, guarded `HAVE_CMACS_CALCULATOR_CHART` — **libregnum optional**, SVG tier stands alone) and the `emacs --calc` argv rewrite (it can *not* use the `--bacon` never-return model: the engine is Elisp, so the Lisp VM must be up). Charts work under pgtk **and** `--lrg`. In the default flag set (`--with-cmacs-calculator`) |
| **lsp** | `cmacs/lsp/` + `lisp/cmacs/` | In-binary LSP language servers: `emacs --cmacs-lsp LANG` runs a pure C/GLib JSON-RPC-over-stdio server via the `--bacon` never-return early-main model (no Lisp VM; stdout is protocol-only). Generic core (io/server/document/registry — a `CmacsLspServerOps` vtable per language) + registry that auto-populates `--help` and the bare/unknown `--cmacs-lsp` error listing. First server: **gnucalc** for `.calc` sheets (needs calculator) — completion/hover/signatureHelp/definition/symbols/semanticTokens/lexical diagnostics over `cmacs-lsp-gnucalc-data.h`, **generated** by `admin/cmacs-calc-builtins-catalog.el` (builtins + registry + constants + units; drift-guarded by ERT). Clients call back into the same binary (`cmacs-lsp.el`; eglot auto-start for sheets, native flymake kept authoritative). In the default flag set (`--with-cmacs-lsp`) |
| **dbexplorer** | `cmacs/dbexplorer/` + `lisp/cmacs/` | Database explorer over `deps/orm-glib`: query, browse schema, edit rows, export. Backends resolve by URL scheme through orm-glib's driver registry (SQLite/PostgreSQL/MySQL today; a new one is a driver + a registration, with no change here). TU split enforced: `-conn.c`/`-query.c`/`-schema.c` see `<orm.h>` and never `lisp.h`, `-defuns.c` never sees `<orm.h>`; handles are integers. Read-only is a per-connection flag the C layer enforces, so MCP/brigade/D-Bus inherit it. Row edits stage in Elisp and apply as one C-side transaction with an affected-rows check. Secrets via auth-source, never in the connection alist. Model/view split (`cmacs-dbexplorer-model.el` owns structs, hooks and registries) so extra views — a libregnum 2D/3D one — are additive. In the default flag set (`--with-cmacs-dbexplorer`) |
| **clawtilla** | `cmacs/clawtilla/` + `lisp/cmacs/` | Client for a **clawtilla agent fleet** (`deps/clawtilla`) -- a daemon that runs many libreclaw agents, each with its own persona, model, credentials, integrations and computer. A CLIENT, not an embedded daemon: the normal use is a `clawtillad` already running, on this machine over its unix socket or on another over TCP, so the fleet outlives the editor and the GTK client can watch the same one. Saved profiles are clawtilla's own `connections.yaml`. **There is no synchronous request primitive**: the library's blocking request turns the caller's main context, which here is the editor's and under `--gowl` the compositor's -- `clawt_client_connect_async`/`_subscribe_async` were added upstream for this. Buffers are magit-shaped (collapsible sections, a transient per buffer) with an ement-shaped transcript (read-only, appends, follows the live edge only when already at it). **Nearly every rule is asked of libclawt rather than reimplemented** -- activity sentence, team tally, run/day boundaries, timestamps, alert tiers, the unread rule, tool-run grouping, markdown -- because a sentence assembled in three clients is three sentences; `admin/cmacs-clawtilla-parity.sh` fails the build when this client reaches less of the daemon than the GTK one does; it sees only declared features, so declare one when you build it. What only a person may do -- show an agent the screen (`cmacs-clawtilla--view-offer`), send a Point and Chat message, change `point.yaml` -- asks `cmacs_dispatch_asked_from_aside_p` in C; a file goes through `cmacs-clawtilla--file-put`/`-get`, never base64 in Lisp. Questions are rows of three tables (`-render.c`, `-view.c`, `-models.c`); the board, schedule and condition models are compiled from `deps/clawtilla/clients/lrg` (the GTK client links them from there; they are in no archive). **The drawn office** (`cmacs-clawtilla-office*.c`, `lisp/cmacs/cmacs-clawtilla-office-view.el`) is clawtilla's own scene and feed hosted in a libregnum view as a **guest** (`cmacs/libregnum/cmacs-libregnum-guest.h`): `frame` runs outside any texture mode and is the only place a texture may load, a guest gets raylib's own clip planes, and it may have the main thread two fifths of the time -- do not remove that limit, 3D on a software renderer is most of a second a frame and that thread is the desktop. A world adapter (native code the DAEMON names) loads only from `cmacs-clawtilla-office-adapter-directory`, nil by default. **A call** (`cmacs-clawtilla-call.c`, `lisp/cmacs/cmacs-clawtilla-call.el`) makes this Emacs the telephone: opening the microphone, the camera or the screen, and unmuting, ask the same gate; muting, hiding and hanging up ask nobody, the mode line says it while the microphone is open, and there is no tool, D-Bus method or verb for it. Everything about one call is in one `Held`, and an event runs Lisp that may hang up, so nothing of it is used after `changed ()`. `doc_org/cmacs/clawtilla-{080,federation,office,110}.org`. In the default flag set The library's auto-reconnect stays off, because its retry blocks: `cmacs-clawtilla-client.c` retries with the async connect. A reply callback never prompts: `cmacs-clawtilla-ask-later`. |
| **stickers** (and emoji) | `cmacs/stickers/` + `lisp/cmacs/cmacs-stickers*.el`, `lisp/cmacs/cmacs-gowl-stickers.el`, `lisp/cmacs/cmacs-gowl-emoji.el` | libresticker-compatible sticker library, and emoji. **The library is libgowl's** (`deps/gowl/src/stickers`: collections of `pack.json` packs under `$GOWL_STICKER_DIR` or `~/.local/share/gowl/stickers`, a sidecar `pack.gowl.yaml` for moods/favourites/an image cache, stat-based refresh -- never a GFileMonitor, which would put work on GLib's default context), shared by the compositor, the Super+space menu (`provider: stickers`, `;name` search), the `stickers` gowl module (paste or copy into the focused window by rules; pastes through gabbrev's `gabbrev-insert-image`, offering the image's own type + a PNG twin made on a worker thread + `text/uri-list`), `gowl-sticker` (CLI; **libarchive lives only there and in `gowl-sticker-manager`**, never in libgowl or Emacs, so imports/exports are an async subprocess from Elisp) and this DEFUN layer (strings in, plists out, no gowl lock, GError freed before signalling). Imports are all or nothing: staged under `.incoming`, every path/link/size/image checked before the library is touched. The paste rules are Elisp (`cmacs-gowl-stickers-*`, `:set` pushes live); the default copy-only list must equal libgowl's `gowl_app_class_default_terminals()` (an ERT test compares them) and gabbrev uses the same table for Ctrl+Shift+V. Emacs frames get `insert-emacs ID` and an inline image instead of a paste. Agents get search/collections/import, never a paste. **Menu prefixes**: `;` searches stickers, `:` emoji. **Emoji** (`cmacs/stickers/cmacs-emoji-defuns.c`, same flag): libgowl's `src/emoji` -- the Unicode table is GENERATED from vendored files (`deps/gowl/data/emoji`, `make -C deps/gowl emoji-data`; `tests/test-emoji-data.sh` fails on drift), user entries in `~/.config/gowl/emoji.yaml`, and use counts in `$XDG_STATE_HOME/gowl/emoji-stats.tsv` SHARED by the menu, the `emoji` module, `gowl-emoji` and these DEFUNs (re-read on mtime, re-read before every write); the module types through `gabbrev-insert` (terminals included), Emacs frames get `insert-emacs TEXT` (text last: it may hold spaces). One index per process: under --gowl the module's tone is the DEFUNs' tone. **Both gowl modules are loaded by default under cmacs --gowl** (`cmacs-gowl-stickers-enabled` / `cmacs-gowl-emoji-enabled` switch them off with `gowl-disable-module`) and **opt-in for standalone gowl** (`modules.<name>.enabled`; `deps/gowl/tests/test-optin-modules.sh`); with a module off, its menu prefix shows a hint row, never a dead end. Agents get `emoji_search`, never an insert. In the default flag set (`--with-cmacs-stickers`; requires gowl) |
| **lattice** | `cmacs/lattice/` + `lisp/cmacs/cmacs-lattice*.el` | Matrix: a thin client of the **lattice daemon** (JSON-RPC lines on a unix socket; protocol in lattice's `docs/architecture/daemon.org`), which has the accounts, keys and sync. `deps/lattice` is the program, built off `all` like tallow (`cmacs-lattice-program` in `src/Makefile.in`, needs cargo >= vodozemac's minimum and sqlcipher, else a NOTICE and the `lattice` on PATH) and installed through its own `install`; it builds with the versions IT pins. **Never link liblattice or matrix-glib**: they bring SQLCipher, which must be the only SQLite of a process, and Emacs links the plain one. `-conn.c` sees GIO and never `lisp.h`, `-defuns.c` the reverse; it checks the socket's owner and the peer's uid before a byte is sent, and **shuts a connection down instead of closing it** while its read is pending (a closed descriptor in the poll set makes `pselect` fail with EBADF, and Emacs aborts on that). Nothing blocks; a handler runs inside a GLib callback and may not ask anything, so questions go through `cmacs-lattice--soon`. Edits, reactions and deletions are kept in tables by their target, because they may come before it; an edit counts only by the message's author. An absent JSON member is the zero value: no `kind` means text. Everything but the room list and the chat is a *page* (`cmacs-lattice-page.el`: a draw function, the events that redraw it, RET runs the line's action). `cmacs-lattice-menu.el` is ONE table for the transient menus and Doom's localleader. Whatever may go to unverified sessions goes through `cmacs-lattice-chat--trusted`. A `call.frame` must always be answered or the daemon sends no more, and its file is read only beside the socket (`cmacs-lattice--frame`). A send to unverified sessions is refused by the daemon and asked about here, for exactly the sessions it named. lattice < 0.53.0 takes `daemon start` for "show the window", so the version is asked first. Games, the dashboard, smart folders, plugins, preferences and QR codes are computed by the DAEMON (its `lattice-daemon-host.c`: `play.*`, `board.*`, `folders.*`, `plugins.*`, `picker.*`, `config.*`, `text.*`) and only drawn here: never reimplement lattice's rules or cryptography in Lisp. An error -33011 is a question for the user; ask it and send the same again with `confirmed` (and `agreed`, counted, for the AI options). **Parity is a test**: `cmacs-lattice-test-parity-*` read `deps/lattice` and fail on a named or slash command with no counterpart here. A header line runs inside redisplay: never ask for a position that has to be worked out there (it hung the window). Which rooms hide their pictures on this device is asked when connected, and until it is known none is fetched (`cmacs-lattice-more.el`). The buffers are in `cmacs-ai-view-exclude-modes`; there is no agent tool, deliberately. `doc_org/cmacs/lattice.org`. In the default flag set (requires glib) |
| **spacemouse** | `cmacs/spacemouse/` + `lisp/cmacs/cmacs-spacemouse.el` | SpaceMouse / 6DOF input via spacenavd. **Motion never reaches Lisp**: the daemon socket is a GSource on the cmacs GMainContext, so a report is read in the main thread inside pselect, shaped (deadzone, sensitivity, inversion, dominant axis) and applied at once to the target camera -- the VR viewer, else the libregnum view in the selected window (orbit/pan/zoom through the same `cmacs_libregnum_render_ctx_*` helpers the mouse uses, so occluder clamps hold), else the 3D lrg frame. Buttons are keystrokes with codes above every keysym range (`SPACEMOUSE_KEY_BASE`), which Emacs names `key-NNN`; `cmacs-spacemouse.el` translates them to `<spacemouse-N>`. libspnav when `pkg-config spnav` finds it, else a built-in client of spacenavd's v0 protocol (also used whenever a socket is named -- the ERT suite plays the daemon on its own socket). No daemon = silent no-op with a 3 s reconnect. TU split: `-proto.c` and `-conn.c` never see `lisp.h`. In the default flag set (`--with-cmacs-spacemouse`; requires glib) |
| **camera** | `cmacs/camera/` + `lisp/cmacs/cmacs-camera.el` | Camera capture over GStreamer: a GstDevice's own source (pipewiresrc before v4l2src), or the xdg Camera portal's PipeWire fd inside a Flatpak (async GDBus, the cmacs context pushed as thread-default so replies land on the main thread), else `videotestsrc` for tests -- `videoconvert ! videoscale ! videorate` to packed RGB into an appsink. **Privacy is the invariant**: nothing opens a camera except `cmacs-camera-start` (or a feature the user started), frames never touch disk (the preview is a PPM *string* for `create-image`), the mode line shows an indicator while open (plus a `gowl-bar-notify` toast), and `cmacs-camera-stop` sets the pipeline to NULL -- device released, light off -- before returning. Frames arrive on the streaming thread; consumers (handtrack) run there under the camera lock, so removing one guarantees it is never called again. `-gst.c` never sees `lisp.h`. In the default flag set (`--with-cmacs-camera`; requires glib) |
| **handtrack** | `cmacs/handtrack/` + `lisp/cmacs/cmacs-handtrack.el` | Camera hand tracking: MediaPipe's palm detector (192, 2016 SSD anchors, weighted NMS) and hand landmarks (224) as ONNX on onnxruntime, on an inference thread fed latest-frame-only by the camera; results reach the main thread through `cmacs_glib_invoke_on_main`, coalesced. The 21 landmarks become libregnum's 26-joint `LrgVRHandState` (5 synthesised: palm, 4 metacarpals), each hand scaled to a standard palm so pinch thresholds are distance-independent, and go through the **same** pinch latch and the shared classifier `cmacs/gesture/cmacs-hand-gesture.c` (factored out of cmacs-lrgvr.c) -- never a second gesture implementation. Desktop samples have no laser (target NONE): pull orbits and a two-hand stretch zooms the libregnum view in the selected window via `cmacs_libregnum_camera_gesture`, in C; taps/palms become `<hand-...>` (key-NNN codes like the SpaceMouse). Builds **without** onnxruntime (`HAVE_ONNXRUNTIME` off: the arithmetic and gestures stay, inference reports unavailable). Models are never downloaded by code paths other than the user-run `cmacs-handtrack-download-models`. In the default flag set (`--with-cmacs-handtrack`; requires camera + libregnum) A bare pointing hand is also a deixis pointer: `cmacs-handtrack-point-history.c` (pure, no `lisp.h`) classifies the pose and keeps a ring of fingertip positions on the camera frame's monotonic clock -- the same clock as the gowl pointer ring, which is the whole feature; cleared on close, never on disk. |
| **lql** | `cmacs/lql/` + `lisp/cmacs/cmacs-lql*.el` | LQL (`deps/libre-query-language`) linked in: `liblql-1.0.a` (the language) **and** `liblql-tools.a` (every source the `lql` program has -- files, git, exec, journal, coredumps, k8s, SQL), plus Elisp-defined editor-state sources (`cmacs-lql-define-source`; buffers, windows, processes, recentf, kill_ring, bookmarks, org_headings, gowl_clients). **Threading is the invariant**: queries run one at a time on a one-thread pool under a private GMainContext; Lisp sources are *snapshotted to JSON on the main thread* before submit (the query names them) and installed as memory-source tables by the worker under the env lock; editor helpers (complete/hover/diagnose/describe/explain/format) only *try* the lock and signal `cmacs-lql-busy` -- the editor never waits on a query. TU split: `-env.c` sees `<lql.h>` never `lisp.h`, `-defuns.c` the reverse; only C strings cross. Byte offsets into SSDATA in, bytes out (Lisp converts). `:ok`/`:text` are interned, not DEFSYM'd (cad/office own them). Grid `cmacs-lql-results-mode` (shared with libresearch), async REPL, eglot runs the tree's `lql-language-server --environment` on a file cmacs writes from `cmacs-lql--describe`. Notes: `cmacs-lql-notes.el` adds `notes`/`note_headings`/`note_links`/`note_properties` over `cmacs-para-roots` (or `cmacs-lql-notes-directories`), regexp-parsed and cached by mtime, snapshot JSON reused via `cmacs-lql-set-source-generation`; never touch a Tramp target from a source. LQL NULL is three-valued (`x != null` is never true; use `is_not_null`). Surfaces: `org.cmacs.Editor1.Lql`/`emacsctl lql`, brigade `lql_query`/`lql_sources`. **Charts** (`cmacs-lql-chart.c`, `lisp/cmacs/cmacs-lql-chart*.el`, `doc_org/cmacs/lql-charts.org`): the C half keeps the WHOLE table by integer id and draws it without the env lock, SVG plus its hit map (librsvg shows no `<title>`, so hover is Emacs's image `:map`) or characters plus roles; the id is made in `job_payload`, on the Lisp thread, so an uncollected payload leaks nothing. Model building cannot be interrupted, so too many rows are refused, not started. Colours come from the Emacs theme, made distinct. MCP `lql_chart` (PNG, C), D-Bus `Lql.Chart` and Org blocks run their OWN redacted query and never draw a chart that is on screen. The cookbook's queries are run by `cmacs-lql-chart-tests`; a `Duration` is microseconds in a result and seconds in a source's rows (`cmacs-lql--result-rows`). On top (`doc_org/cmacs/lql-dashboards.org`): **dashboards** (`cmacs-lql-dashboard.el`) are overlays and never write the file, and run nothing until the person has read the queries (trust is a hash of file name + queries; checked again at every tick; no yes in an agent context) -- keep that check before any run, LQL has `exec`; **predictive watches** (`cmacs-lql-watch-predict.el`, `:forecast`/`:anomaly`) hang on `cmacs-lql-watch-run-functions` and are silent unless samples and MASE say otherwise; **`clawt_*` sources** (`cmacs-clawtilla-lql.el`) read an event-fed cache, never a daemon, and show a model nothing unless `cmacs-clawtilla-lql-expose-to-agents`; **chart anything** (`cmacs-lql-chart-any.el`). Do not `require` an LQL file from another package's after-load (recursive load); register a lazy function from the autoloads instead. LQL headers are `-isystem`; every object is order-only on the LQL build (its `build/<type>/include` is in ALL_CFLAGS). In the default flag set (requires glib) **Watches** (`cmacs-lql-watch.el`): a query as a subscription that fires when its result hash changes; one timer, one watch query in flight, skips when the engine is busy or no named Lisp source's generation moved, backs off on errors. Sinks: podomation `on_lql_watch`, the bar, toasts; agent-owned watches (`lql_watch`) die with their run and cannot see `activity` without `cmacs-journal-expose-to-agents`. A watch's `:bar` creates its own bar slot. |
| **cad** | `cmacs/cad/` + `lisp/cmacs/cmacs-cad*.el` | Parametric CAD over `deps/cad-glib` (Manifold mesh CSG + OpenCASCADE B-rep + SolveSpace sketches). A part is a text file: `.cad` (s-expression DSL, `cmacs-cad-mode`) or `.ccad` (crispy C calling the flat `cad_*` API); both evaluate to one `CadDocument` (solids, feature trees, params, sketches), rendered as libregnum CAD nodes. Assemblies (`defassembly`: mates, drivable joints, BOM, interference), a constraint sketcher, mesh/B-rep viewer, slicing to G-code (PrusaSlicer, native or flatpak) and printers, Org Babel blocks, and the "vibe CAD" MCP tools (`cad_set_source`/`cad_patch_source` edit-and-evaluate, `cad_snapshot`, `cad_export`, ...). **Invariants**: cad-glib's archive is linked once into temacs (static-lib dedup); C++ exceptions never cross out of cad-glib's OpenCASCADE wrapper; the s7 evaluator behind `.cad` is compiled with nothing in it that opens, reads or runs a file, and a per-block hook enforces the step + wall-clock budgets even in pure loops, because part source is AI-edited and auto-evaluated (`(import "...")` still reads a mesh file by path). A `.ccad` part is unsandboxed C: it runs only after the user said yes to that text at that path (`cmacs-cad-code-ensure`); agents, RPC and batch are never asked and are refused. `doc_org/cmacs/cmacs-cad.org`. In the default flag set (`--with-cmacs-cad`; requires libregnum + glib, `opencascade-devel` + `eigen3-devel`) Path-traced stills (`cmacs-cad-render.el`, `cad_render_still`; `cmacs/libregnum/cmacs-libregnum-still.c`, `cmacs-libregnum-still.el` for any `.rlevel`) run in a niced CHILD Emacs, CPU only, and never touch a window; `glb` is an export format. Endless recursion is stopped by a stack check in the same per-block hook; the cad tools that evaluate are async, `cad_snapshot` excepted. |
| **tallow** | `lisp/cmacs/cmacs-tallow.el` | Tallow (`deps/tallow`) out of the box. **Nothing is linked into Emacs**: `src/Makefile.in` builds the toolchain (`all: cmacs-tallow-toolchain`), top-level `make install` runs tallow's own install (an installed `tallow` needs its runtime/std/pc files). Upstream `tallow-mode` (`deps/tallow/editors/emacs`) + eglot on `tallow lsp` + format on save; REPL is a *subprocess* over `tallow-suet repl --json` (a panic must not take the editor -- or the gowl session -- down); dape configs `tallow` (gdb) and `tallow-suet` (time travel). Binaries found in-tree first (`build/{debug,release}`), then PATH. Builds on GLib >= 2.80: GLib 2.80-2.84's GLibUnix GIR lacks the `shadows` annotation 2.86 added, which tallow >= 0.35.6 supplies itself (`gir_late_shadows`). In the default flag set |
| **libresearch** | `lisp/cmacs/cmacs-libresearch.el` | libresearch client with **no submodule**: rides cmacs-ai's transport (`cmacs-ai-libresearch.c`). One resolver, `cmacs-ai-libresearch-endpoint` (explicit URL > authinfo entry with `login libresearch` > `LIBRESEARCH_URL` > localhost), used by the client AND every AI surface; `web_search` `auto` prefers a *configured* server. Search grid derives from `cmacs-lql-results-mode`; `/` refines locally with LQL (`results` source). Requires `--with-cmacs-ai`; in the default flag set |

The large subsystems have non-obvious internals (gsurf's focus-handoff model, libregnum's
real-time render pipeline, the ai/MCP tool bridge). Read `doc_org/cmacs/*.org` and the
relevant memory file (e.g. `gsurf-embedding.md`) before touching them.

## Feature flags (`IS-CMACS-*`)

`cmacs/core/cmacs-features.c` is **always linked** (even in an upstream-shaped build with
every cmacs feature off) and is the single source of truth for which subsystems were
compiled in. For each `--with-cmacs-<name>` / `--enable-cmacs-<name>` option it defines an
always-bound Lisp variable `IS-CMACS-<NAME>` (= `t` when compiled in, else `nil`) plus a
lower-case `is-cmacs-<name>` alias, so a user config can branch on a feature without a
`void-variable` error, e.g. `(when IS-CMACS-AI (global-set-key (kbd "C-c a a") #'cmacs-ai-chat))`.
It also exposes `(cmacs-compiled-features)` (the list of enabled feature symbols); `cmacs.el`'s
`cmacs-feature-p` / `cmacs-features` and the `org.cmacs.Editor1.Instance` D-Bus feature list
both derive from the same `#ifdef HAVE_CMACS_<NAME>` table. **Adding/renaming a configure
option means editing this one file** (see the discipline rule above). make-docfile parses
`DEFVAR_BOOL` textually, so each flag must stay a literal source line — no macro or loop.

## Critical invariants (breaking these causes non-deterministic crashes)

**GLib event loop.** cmacs does NOT replace Emacs's event loop — `cmacs-glib-loop.c` hooks
Emacs's `pselect()` in `process.c` (`cmacs_glib_prepare` before, `cmacs_glib_dispatch`
after). GLib callbacks may eval Lisp, and Emacs's `signal_or_quit` aborts if
`waiting_for_input` is true during a Lisp error. `cmacs_glib_dispatch` MUST clear
`waiting_for_input` before dispatch and restore it after — else `Fatal error 6: Aborted`.
(`g_main_context_iteration` via `cmacs-glib-iteration` bypasses this guard — only call it
when you know Emacs is not in input-wait.) The context is dispatched on the main thread
only; `cmacs-glib-iteration` signals on a Lisp thread. **C that calls Lisp from a GLib
callback uses `cmacs_dispatch_safe_callN` / `cmacs_dispatch_safe_callN_value`** (or their
fixed-arity forms): errors and throws stop there, because a `throw` over GLib's dispatch
loop leaves the context acquired and no source ever runs again. A dropped throw is a
*Messages* line; a `while-no-input` one is put back as the pending quit and fires once
GLib has returned. **What only a person may do (unlock the session, approve a paid job,
fill a secret) asks `cmacs_dispatch_asked_from_aside_p ()`; never write a second copy.**
It is true under a dispatch, on a Lisp thread, in a timer, a process filter or a hook, for
anything that is not a command the command loop started, and in an agent's or RPC context;
the client's own form cannot bind its way past it. It does not see a command the client
redefined or advised. A test of one runs in batch (let through) or by a key on a pty.

**Static library dedup.** crispy/yaml-glib objects are embedded in several archives,
possibly from different commits. `src/Makefile.in` leaves each library in one archive
and links stripped copies (`src/*-dedup.a`) of the others, naming the objects from the
canonical sources. **NEVER use `-Wl,-z,muldefs` or `--allow-multiple-definition`** —
they silently pick one impl → ABI mismatch → non-deterministic crashes. A duplicate is
a link error, and there are no legitimate ones.

**GC roots.** A `Lisp_Object` stored in GLib-allocated memory needs GC protection
(`staticpro` or specpdl); otherwise GC crashes.

## Stale Elisp cache pitfall (#1 cause of "my change isn't working")

Emacs prefers `.elc` and native `.eln` over `.el`, and the async native compiler may have
cached a stale intermediate. After editing any `lisp/cmacs/*.el`:

```bash
rm -f lisp/cmacs/CHANGED.elc
rm -f native-lisp/*/CHANGED-*.eln
rm -f ~/.config/emacs/.local/cache/eln/*/CHANGED-*.eln ~/.config/emacs/eln-cache/*/CHANGED-*.eln
```

Verify with `(locate-library "NAME")`. When in doubt: `rm -rf native-lisp/ lisp/cmacs/*.elc`.
If you also changed C DEFUNs, force a relink (see Rebuild rules).

**`git stash` does NOT revert Elisp behaviour.** `.elc`/`.eln` are gitignored, so
they survive the stash and Emacs still prefers them — a "is this failure
pre-existing?" check done by stashing sources re-runs the exact code it was meant
to rule out, and answers confidently wrong. Bind the feature off
(`(setq cmacs-libreclaw-context-function nil)`), or use a worktree at the older
commit, which has its own build tree.

## Documentation

Maintained in two formats that must stay in sync — **update both**:
`doc_org/cmacs/*.org` (interactive, primary) and `doc/cmacs/cmacs.texi` (Info manual).

A third, agent-facing summary lives in **`skills/cmacs/`** (the `/cmacs` skill:
`SKILL.md` + `references/` + `templates/` + `scripts/cmacs-probe.sh`) and must track both
(see *Keep the `/cmacs` agent skill in sync* above). It is Markdown because skills are;
repo paths inside it are code spans, never links, because the bundle is installed as a
copy. `make install-skill` installs it (copy to `~/.agents/skills/cmacs`, linked into
`~/.claude/skills` and `~/.grok/skills`, collisions archived under
`~/.agents/.agent-skills-backups/`), `make install-skills` adds the skills the deps ship
(`gowl-msg`, `gowl-hop`, `gsurf`, `lql`, `tallow`, `podomation-dsl`, `skill-libregnum`,
`clawtilla`), `SKILLS_LINK=1` links the checkout instead, and a dep skill already linked
to another checkout is kept unless `FORCE=1`. Logic: `skills/install-skill.sh`; the same
recipes exist as `just install-skill[s]`, which work in an unconfigured tree.

## Code style

- GNU Emacs C conventions (see `CONTRIBUTE`); `/* */` comments only, no `//`.
- Lisp DEFUN names `cmacs-`; C public `cmacs_`, internal `static`.
- Commits: Conventional Commits with scope (`feat(gowl):`, `fix(bacon):`, `docs:`);
  message lines < 78 chars (hook-enforced).
- License: AGPL-3.0-or-later on cmacs files.

## Testing

`make -C test check-cmacs` — ERT tests, one file per subsystem in `test/cmacs/`.

**Run `just verify-fresh` before trusting any test result** (yours or a
pre-existing-failure check). It compares every build artifact — test and
`lisp/cmacs` `.elc`, `libcmacs-api.so`, bacon/gsurf/gowl modules, the gowl
portal, dep archives, the `src/emacs` link — against its real dependency list
(make database, `.d` files, pattern rule) and prints the rebuild command for
each stale one; `--fix` runs them (under `flock "$CMACS_BUILD_LOCK"` when set).
`check-cmacs` and `just test-gowl` already run it as a `--gate`, so a stale
tree fails fast; `CMACS_SKIP_FRESH_CHECK=1` bypasses that. A new runtime
artifact that is built "only when absent" or by a sub-make nothing names
belongs in its class table (`vf_register_classes` in
`admin/cmacs-verify-fresh.sh`), with a case in
`test/cmacs/cmacs-verify-fresh-tests.el`. Details: *Before trusting a result*
in `doc_org/cmacs/build.org`.

**Performance claims go through `just perf-compare`, not a stopwatch.**
`admin/cmacs-perf.sh` (workloads in `admin/cmacs-perf/`, ported from
neomacs-perf) runs 43 deterministic workloads in batch or a real `-nw`
frame, keeps a sample only when the workload proves its result, and
counts instructions/cycles with `perf stat` over the timed window only.
Gate on cycles, read instructions beside them; wall time on this host
measures whatever image build is running next door. The baseline must
be its own build tree (a worktree), never an old `src/emacs-32.0.50.N`.
A new workload removes anything global in `:teardown` and checks
`cmacs-perf-compiled-p` for Lisp loops. Details: `doc_org/cmacs/perf.org`.

**Gate tests on the primitive, not on a feature name that does not exist.**
`cmacs-feature-p` (cmacs.el) knows the configure-time names from
`cmacs_feature_names[]`; `gobject` is not one (the bridge ships with `glib`), so
`(skip-unless (cmacs-feature-p 'gobject))` skipped every GObject test in every
run for months and the suite proved nothing. Use `(fboundp 'gobject-new)` and
friends. A suite whose log says "N skipped" for a subsystem that is built has
this bug.

**A bundled archive or module rule needs `FORCE`.** `src/Makefile.in` names no
sources for them, so without it make asks only whether the file is *there*:
`libcmacs-api.so`, the bacon modules, `libbacon-1.0.a`, `libgsurf.a` and the
screensaver modules all went stale that way. With it the dep's own make decides,
which is a no-op of a second or two. `cmacs-packaging-bundled-archives-are-forced`
checks the rules.

**Test `.elc` files go stale across a rebuild, and lie about it.** The runner
loads `test/cmacs/*.elc` in preference to the `.el` unless `TEST_LOAD_EL=yes`, and
upstream's `%.elc: %.el` rule names only the source — so an object written by an
earlier `src/emacs` stays "up to date" forever. In this tree that is a rebuild
every few minutes. Symptom: a pile of failures in suites you never touched, with
conditions like `void-variable <a macro-defined test symbol>`. `test/Makefile.in`
now lists the byte compiler as a prerequisite (marked `## CMACS:`), so a rebuilt
Emacs recompiles them; **re-run `./config.status test/Makefile` after a merge
drops that hunk**. The manual escape hatch is still `rm -f test/cmacs/*.elc`.

**Known-failing upstream test.** `emacs-tests/seccomp/allows-stdout` dies `SIGSYS`
(exit 159) and is *expected to*: `lib-src/seccomp-filter.bpf` whitelists the
syscalls an upstream-shaped Emacs makes at startup, and cmacs links GLib/wlroots,
whose init reaches outside that set before any Lisp runs. Not a regression, not
worth chasing. To prove any other post-merge failure is likewise pre-existing, run
it against the newest `src/emacs-32.0.50.N` predating the merge — the build keeps
every previous binary there.

## Debugging crashes

`coredumpctl dump --output=/tmp/emacs-core`, then launch the gdb-debugger agent
(`.claude/agents/gdb-debugger.md`) — it knows Lisp_Object decoding and cmacs internals.
Common patterns: SIGABRT in `signal_or_quit` → `waiting_for_input` guard; varying
backtraces → static-lib duplicate symbols; GC crash → unprotected Lisp_Object in GLib memory.

## Agent/tooling gotcha

**NEVER kill by pattern on a developer machine — `pkill -f`, `pkill`, `killall`.** This
host builds immutablue / hyacinth-macaw / kuberblue images concurrently with cmacs, and
their command lines contain `buildah build`, `Containerfile`, `--no-cache` and `:44` —
every pattern specific enough to look safe for a cmacs build matches those too. Record
the PID you started and signal that PID. When hunting a PID, print the candidates for a
human to read before signalling anything. And note that **buildah ignores SIGTERM for a
while**: a `/proc` check immediately after a signal showing `state=S` is NOT proof the
process survived — it can die seconds later, so re-check before reporting.

**`pkill`/`grep` exit-1 cancels the whole Bash tool batch** (set -e-like behavior): append
`|| true`, end build/process scripts with `exit 0`, and run build/kill/verify as one Bash
call per message so an exit-1 can't nuke sibling calls. Process-killing steps also need
`dangerouslyDisableSandbox: true`.

## Container images (build once, install anywhere)

`./build-container [TARGET]` builds a distro image; `./install-from-container` unpacks one
onto a host **and is also the update command**. The point is machines that cannot afford
to build: a 2- or 4-core box takes *hours* from source and about a minute to unpack. The
image is `FROM scratch` holding only `/usr` + `/etc`, which is also how immutablue
consumes it.

- **Updating prunes, and that is the whole reason for the manifest.** The install records
  every path it wrote to `/usr/share/cmacs/container-manifest`; a later run copies the new
  image over the top, then deletes what the previous image had and this one does not.
  Without it a renamed `.so` lingers and `ld.so` keeps loading it — worse than a missing
  file, because everything works until it doesn't. **Copy first, prune second**: a crash
  between them leaves both versions' files (still runs) rather than neither. A path a package of the system owns is never pruned, and `/usr/share/info/dir` is the system's. Only paths
  from our own manifest are deletable, files and symlinks only, never directories.
- **Unlink, then write.** The copy is `tar | tar --keep-directory-symlink`, never
  `cp -a`: `cp` writes into a running binary ("Text file busy") and into mapped
  libraries, writes through a symlink, and cannot merge into Arch's `/usr/lib64`.
  Because that is a symlink, the prune compares paths with their directories resolved.
- **`/etc` belongs to the administrator.** A file there is replaced only while it is
  what the last install wrote (`/usr/share/cmacs/container-etc-sums`); an edited one is
  kept and the new version goes beside it as `NAME.cmacs-new`. `make install` picks the
  PAM profile through `admin/cmacs-install-pam.sh`: `etc/pam.d/gowl` (system-auth) or
  `etc/pam.d/gowl.debian` (common-auth). The wrong one refuses the right password.
- **Compatibility is checked against the machine, not the tag.** Comparing the image's
  `distro`/`arch` against its own tag is circular — they always agree — so it can never
  catch an Arch image being unpacked on Fedora. It reads `/etc/os-release`, `uname -m`
  and `VERSION_ID`. `--prefix` skips the check (staging is not installing).
- **Rootless needs `podman unshare`.** `podman mount` fails rootless, which is exactly the
  `--prefix` case; the script re-execs itself once under `podman unshare`. `--local` also
  passes `--pull=never`, since `podman create` otherwise pulls on a missing name.

**`just distrobox TARGET` (alias `dbox`)** is the box-shaped sibling: same targets and
base images, but it builds inside a long-lived `cmacs-<distro>-<version>` (or `cmacs-arch`)
distrobox and installs into that box's `/usr` (`admin/cmacs-distrobox.sh`). It builds in
`build/distrobox/<box>/`, a **sources-only** copy (tracked files, never host artifacts),
never in the checkout -- the build is in-tree, so the host's objects would be replaced.
Every step is resumable; the inside step runs under `env -i` so host
`PKG_CONFIG_PATH`/linuxbrew cannot leak in -- yet the host's `/home/linuxbrew` is
symlinked into the box (brew bottles only run from that prefix), so brew programs
work there interactively, and host tools (`podman`, `systemctl`, `journalctl`, `steam`,
…) are symlinked to `distrobox-host-exec` in the box's `/usr/local/bin`
(`forward_host_commands`). It also writes *Emacs* / *Emacs (Client)* `.desktop` entries
(`export_desktop_entries`), which the Steam Frame's *Launch a program* list shows. The Wayland-from-source step lives in
`admin/cmacs-build-wayland.sh`, shared with the Containerfile -- edit it there, once.

The target is inferred from its **shape** — `arch`/`archlinux`, `NN.NN` (Ubuntu),
`NN` (Fedora, the default: 44). The Containerfile takes `BASE_IMAGE`, `CMACS_DISTRO`,
`CMACS_RELEASE`; `CMACS_DISTRO` selects the package manager and everything after the
package install is identical, because it is all `make`.

- **An opportunistic `apt-get install` must pass `--no-remove`.** Everything after
  the main install in the Debian branch may be absent on a given release, so failure
  is swallowed with a `NOTE` — which means apt is also free to satisfy one by
  *deleting* packages the main install already put there, invisibly. On 26.04
  `libmariadb-dev` conflicted with the `libmysqlclient-dev` that
  `libocct-data-exchange-dev` pulls in via VTK and GDAL; apt removed six packages
  including the OCCT headers, and cad-glib failed on `IGESControl_Reader.hxx` six
  thousand log lines later. Probe with `pkg-config` before asking for a package that
  something else may already have satisfied. Same rule in `install-deps`, more so —
  that one runs on a workstation.
- **No `#` comments inside a `RUN`.** Continued lines are joined, so a comment
  swallows the rest of the command. Put the explanation above the instruction.
- **Per-distro package lists live in the Containerfile**, deliberately — a container
  needs `curl`/`git`/`ca-certificates` a dev box already has, and not the dev extras.
  `install-deps` stays the source of truth for the *host* question, which is what
  **`./install-deps --packages [PLATFORM]`** answers (`just deps-list [PLATFORM]` wraps
  it): one paste-ready install command on stdout, all commentary on stderr, and it needs
  no configured tree — the machine that needs the list is the one that cannot build yet.
  Deliberately NOT a make target: a target defined before `include Makefile` in
  `GNUmakefile` becomes make's **default goal**, so a bare `make` stopped building Emacs
  and printed a package list, exiting 0 as though the tree were up to date.
- **Ubuntu 24.04 builds wayland/wayland-protocols/pixman/wlroots from source** (noble has
  wlroots 0.17 / wayland 1.22 / pixman 0.42). The probe is on `pkg-config`, not the distro
  version, so a release that catches up takes the fast path with no edit. Two silent traps
  guarded there: (a) `--libdir` must be the **multiarch triplet** — installing to
  `/usr/lib` does not shadow the distro's, `/usr/lib/<triplet>/pkgconfig` is searched
  first and meson reports "found 1.22.0" with 1.23.1 sitting right there; (b) each
  component installs **twice**, once into the builder and once into a scratch `DESTDIR`
  whose *libdir alone* is staged — a library only in the builder is not in the image, and
  the result links 1.23 symbols and lands on a 1.22 host. Headers are deliberately not
  staged.
- **`/usr/share/cmacs/container-release`** records distro/release/libdir/arch/version/
  `bundled_wayland`. `install-from-container` refuses a mismatched distro or arch (`--force`
  overrides), because those binaries are linked against that distro's libraries and the
  failure otherwise surfaces much later as an unresolved symbol.
- **The libdir in `/etc/ld.so.conf.d/cmacs.conf` is read off the staged tree**, never
  hardcoded — Fedora/Arch `/usr/lib64/cmacs`, Debian/Ubuntu `/usr/lib/<triplet>/cmacs`. A
  wrong path is silent: `ldconfig` happily caches a directory that does not exist.
- **A `for dep in ...` loop takes the exit status of its LAST iteration.** A dep whose
  `make install` failed mid-loop left the build green for a long time (that is how gowl's
  broken `install-headers` went unnoticed). Every step in that loop now `|| exit 1`s.
- **A dependency with two coexisting versions only ever exercises the newer one here.**
  gowl picks the newest wlroots present, so a box with 0.19 *and* 0.20 never compiles the
  0.19 path — and 0.19 differs: its `wlr/` headers `#include "<proto>-protocol.h"` by bare
  name (the consumer must run wayland-scanner), while 0.20 uses a shipped
  `<wayland-protocols/…-enum.h>`. Fedora 43 is 0.19-only and could not build gowl at all.
  Same shape with libeis: `EIS_EVENT_SEAT_DEVICE_REQUESTED` is 1.6-only, F43 has 1.5.
  Both are now pkg-config-probed, and `deps/gowl/tests/test-protocol-headers.sh` checks
  **every installed** wlroots version rather than the selected one — checking the selected
  one would reproduce the blind spot. `make WLROOTS=0.19` in `deps/gowl` builds the older
  path locally, which is vastly cheaper than finding out inside a container.
- **Never compile shipped code for the builder's CPU.** The image is installed on
  every generation of x86_64 (and aarch64); `-march=native`, or a CMake project's
  `*_NATIVE` default, makes it SIGILL on any CPU without the builder's extensions --
  bundled ggml did, on an AVX-512 builder, and took `--gowl` sessions down on the
  first speech-to-text call (venture #274). ggml is now shared with one
  `libggml-cpu-<level>.so` per instruction level, chosen at run time by
  `cmacs_whisper_backends_ensure()` (never `ggml_backend_load_all()`: it searches the
  cwd). Faster code elsewhere asks the CPU first (`__builtin_cpu_supports`) and keeps
  a fallback. `admin/cmacs-isa-check.sh` refuses `%ymm`/`%zmm` outside the variants,
  its allow lists (functions, and Rust backend modules by path) and GCC `target_clones` versions (known by their resolver) -- the Containerfile runs it over the staged image, `just
  isa-check` over the tree and, with qemu-user, starts Emacs on emulated Nehalem and
  Haswell.

## Android APK build

Containerized (`podman`/`docker`), two paths:
- `just android-repack` (recommended) — repackages upstream Po Lu's prebuilt APK with our
  Doom bundle. Works around a libhwui-mutex crash the from-source build hits on
  Samsung Fold 5 / Android 16.
- `just android-build` — cross-compile from source (`Containerfile.android`); crashes on
  Fold 5, kept for hacking Emacs C internals.

Helpers: `just android-image` / `-deviceinstall` / `-logcat-snapshot` / `-addr2lib`.
First on-device run: `M-x doom-sync` once. No native-comp on Android.
Details in `build-aux/android-*.sh` and the manual.
