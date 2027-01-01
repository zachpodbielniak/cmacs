# Building and installing cmacs

How to get a working cmacs binary, keep it fresh, and avoid the stale-artifact traps that make changes look like they "did nothing".

## Fresh clone: one command

```bash
just bootstrap      # install-deps -> submodules -> autogen -> configure -> clean-stale-lisp -> build
```

Idempotent; re-running on a built tree is cheap. The package step is the only sudo part: `CMACS_SKIP_INSTALL_DEPS=1 just bootstrap` skips it (CI, immutable hosts). Distro detection reads `ID` then `ID_LIKE` from `/etc/os-release`, then falls back to whatever package manager is on `PATH`.

## Dependencies

| Command | Use |
|---------|-----|
| `just check-deps` (= `./install-deps --check`) | Report EVERY unsatisfied pkg-config module/tool at once. Use this instead of rebuilding to find deps one by one. |
| `./install-deps --packages fedora` | One paste-ready install command on stdout (commentary on stderr). Needs no configured tree. PLATFORM: fedora, debian, arch, macos, freebsd. |
| `just deps-list [PLATFORM]` | Wrapper for the above. |
| `./install-deps --list` | Grouped package list (dry run). |
| `./install-deps` (= `--system`) | Install the system packages; all the build needs. `--from-source` additionally installs crispy, bacon, gowl, ... into `/usr/local`; cmacs does not use them. |

On an immutable host (Immutablue/Silverblue) do NOT `dnf install`: take the `--packages fedora` list and layer it into the image build.

```bash
./install-deps --packages fedora 2>/dev/null     # just the dnf line
just check-deps                                   # what is still missing
```

## Configure flags

The canonical full flag set is `configure_flags :=` in the `Justfile` (single source of truth for every `just` recipe). Print it with `just show-configure-flags`. It is `--with-pgtk --with-cairo --with-dbus --with-harfbuzz --with-modules --with-native-compilation=aot --with-tree-sitter --with-xwidgets ...` plus every `--with-cmacs-*` subsystem and `--enable-cmacs-cpatch --enable-cmacs-deps-debug` (in-house deps at `-O0 -g3` for gdb/cintrospect; libregnum stays `-O2`).

- `just configure [EXTRA]` runs configure with that set.
- `just config-summary` shows the active summary — catches silently dropped flags.
- Every feature auto-detects system packages and falls back to bundled `deps/` submodules.
- New `--with-cmacs-<name>` must also land in: `Containerfile`, `Justfile` `configure_flags`, `README.org`, `AGENTS.md`, `doc/cmacs/cmacs.texi`, `doc_org/cmacs/build.org`, and an `IS-CMACS-<NAME>` entry in `cmacs/core/cmacs-features.c`.

By hand:

```bash
./install-deps
./admin/cmacs-submodules.sh     # NOT bare `git submodule update --recursive'
./autogen.sh
./configure $(just show-configure-flags)
make -j"$(nproc)"
```

`cmacs-submodules.sh` writes per-repo skip config for nested copies of deps cmacs already carries (crispy, yaml-glib, mcp-glib, ...), which a fresh clone lacks. It also deinits a skipped copy cloned before its skip, which otherwise shows as "modified content" after every `just sync`. A copy with uncommitted edits, or with a HEAD no remote branch contains, is kept with a warning.

## libregnum: one checkout, one shipped copy

- `deps/libregnum` is the only libregnum. gsurf, screensavers, lattice, clawtilla and gst do not vendor it: `LRG_BACKEND=1` turns it on, `LRG_DIR` (default `../libregnum`) names the checkout. Never add it to them as a submodule. cmacs passes `LRG_BUILD=0` to gsurf and screensavers so they never rebuild its archive without CAD.
- `make install` and the container image install it for the system: `lrgldr`, `lrgeditor`, `lrgeditorctl`, `lrgpack`, `lrgmaterial`, `lrghrtf`, `lrgrelay`, `liblibregnum.so.0`, headers, typelibs, data. Immutablue gets them from the cmacs image; its gst and gsurf have no `--lrg`.
- Build and install use one argument list, `CMACS_LIBREGNUM_ARGS` in `src/Makefile.in`. Other arguments rebuild it.
- `admin/cmacs-libregnum-check.sh USR` checks an installed or staged tree. The image's script backends are crispy and Lua only.

## Rebuild rules

| You changed | Do |
|-------------|----|
| C in `cmacs/` | `make -j$(nproc)`; if it did not relink: `rm -f src/temacs && make -j$(nproc)` (or `just relink`) |
| `configure.ac` | `./autogen.sh` then `./configure` again. Bare `autoconf` produces a broken configure (gcc detected as clang, year-2038 failure). |
| New subsystem | `git add src/cmacs-<name>-*.c` symlinks (tracked; `gl-stamp` needs them) |
| `cmacs/api/` | `make` (or only it: `make -C cmacs/api all`) |
| `cmacs/bacon/modules/` | `make -C cmacs/bacon/modules BACON_DIR=$PWD/deps/bacon API_DIR=$PWD/cmacs/api` |
| gowl modules | `just gowl-modules` (builds the debug tree `just gowl` loads); `make build/.../x.so` is a no-op |
| `lisp/cmacs/*.el` | clear compiled caches (below) |
| A temacs-linked object | nothing; pdumper image regenerates |

## Stale `.elc` / `.eln` (the #1 "my change isn't working")

Emacs prefers `.elc` and native `.eln` over `.el`. After editing `lisp/cmacs/FOO.el`:

```bash
rm -f lisp/cmacs/FOO.elc
rm -f native-lisp/*/FOO-*.eln
rm -f ~/.config/emacs/.local/cache/eln/*/FOO-*.eln ~/.config/emacs/eln-cache/*/FOO-*.eln
```

- `just clean-elisp` does this for every `cmacs-*`; `just clean-eln-all` nukes all native output.
- Verify with `(locate-library "FOO")`.
- A new `;;;###autoload` in a new file needs `make -C lisp autoloads` + rebuild.
- `git stash` does NOT revert Elisp behaviour: gitignored `.elc`/`.eln` survive. Use a worktree at the old commit or bind the feature off.
- A new C DEFUN invalidates every `.eln`; never rebuild under a running cmacs that shares the cache.

## Before trusting a build or test: `just verify-fresh`

`admin/cmacs-verify-fresh.sh` compares every artifact (test and lisp `.elc`, `libcmacs-api.so`, bacon/gsurf/gowl/screensaver modules, gowl's tools and portal, dep archives, `src/emacs` link) against its real dependency list and prints a rebuild command per stale one. Read-only by default (sandboxed via bwrap).

```bash
just verify-fresh                 # report
just verify-fresh --fix           # run the rebuild commands
just verify-fresh --only 'gowl-*' # subset
```

`check-cmacs` and `just test-gowl` already run it as `--gate`; `CMACS_SKIP_FRESH_CHECK=1` bypasses.

## Warning baseline

Full rebuild = a known baseline of ~188 warnings (GCC 16; `-Wuseless-cast`, `-Wdouble-promotion`, a tail, and upstream/dep ones). The bar is zero NEW warnings. Incremental `make` recompiles nothing and proves nothing — force the full pass:

```bash
touch src/config.h && make -j"$(nproc)" 2>&1 | grep -oE '\[-W[a-z=-]+\]' | sort | uniq -c | sort -rn
```

Third-party `-I` is rewritten to `-isystem` in `configure.ac`; a new `PKG_CHECK_MODULES` must add its `CMACS_*_CFLAGS` to that list.

## Running a local build

| Recipe | What |
|--------|------|
| `just run [ARGS]` | `src/emacs` with the local env |
| `just gowl [ARGS]` | `src/emacs --gowl`, nested at `GOWL_OUTPUT_SIZE` (default 1920x1200); depends on `gowl-modules` |
| `just gowl-gdb` / `just gowl-valgrind` | same, under gdb / valgrind |
| `just batch EXPR` | `src/emacs -Q --batch --eval EXPR` |
| `just ctl ARGS` | runs `./src/emacsctl ARGS` |

`just run`/`just gowl` export: `CMACS_LISP_DIR`, `CMACS_MODULE_DIR` (bacon `cmacsgi`), `CMACS_GSURF_MODULE_DIR`, `CMACS_GOWL_MODULE_DIR` (`deps/gowl/build/debug/modules`), `GOWL_MENU_FILE` (tree's `deps/gowl/data/menu.yaml`), `CMACS_SCREENSAVER_MODULE_DIR`, `CMACS_SCREENSAVER_RENDER_BIN`, `GI_TYPELIB_PATH` (libregnum + graylib typelibs). Without them an installed system copy may win over the tree.

## Parallel work: worktree with incremental build (summary)

Full rebuild ~20 min; copy artifacts so the worktree builds in minutes. Note the user works on `master` in this repo by default — only use this when asked.

1. `git worktree add ../cmacs-wt -b my-feature && cd ../cmacs-wt`
2. `./admin/cmacs-submodules.sh`
3. `rsync -aH --exclude='.git' /var/home/zach/source/projects/cmacs/ ./`
4. `./configure $(cd /var/home/zach/source/projects/cmacs && ./config.status --config | tr '\n' ' ')`
5. Touch every `*.o *.a *.eln *.elc *.pdmp` plus `src/emacs src/temacs` so outputs are newest.
6. `make -j"$(nproc)"`; a second `make` must be a near no-op; `src/emacs --version`.

Gotchas: mtime ordering (step 3+5), absolute paths in Makefiles (step 4), and absolute symlinks in gowl/gsurf/clawtilla build dirs still point at the main tree. Never `git submodule deinit --all` in a worktree. Cleanup: `git worktree remove ../cmacs-wt`.

## Containers and boxes

| Command | Purpose |
|---------|---------|
| `./build-container [TARGET]` / `just container TARGET` | Build a `FROM scratch` image holding `/usr` + `/etc`. TARGET: `44` (Fedora, default), `24.04`, `26.04`, `arch`, `freebsd-15.1`. `--push`, `--only-push`, `--jobs N`, `-- BUILDAH ARGS`. |
| `sudo ./install-from-container [TARGET]` | Install AND update (same command). Prunes files the previous image had via `/usr/share/cmacs/container-manifest`. `--check`, `--dry-run`, `--local`, `--prefix DIR`, `--no-prune`, `--force`, `--tag`. Refuses distro/arch mismatch read from the machine. Files are unlinked and rewritten, so it is safe under a running session. An edited `/etc` file is kept, the new one goes beside it as `NAME.cmacs-new`. A file a system package owns is never pruned, and the manuals go into the system's Info directory with `install-info`. |
| `just distrobox TARGET` (`dbox`) | Build + install into a long-lived `cmacs-<distro>-<ver>` box from a sources-only copy under `build/distrobox/<box>/`; exports binaries to `~/bin/export`. |

`/usr/share/cmacs/container-release` records distro/release/libdir/arch/version. Use podman + `Containerfile`, never docker.

One image runs on every CPU generation, so shipped code never targets the builder's CPU (no `-march=native`, no CMake `*_NATIVE=ON`): ggml ships per-level `libggml-cpu-*.so` chosen at run time. `admin/cmacs-isa-check.sh` refuses `%ymm`/`%zmm` (SVE on aarch64) elsewhere, except in GCC `target_clones` versions and the listed CPU-selected Rust backends (`CMACS_ISA_ALLOW_RUST`, lattice's encryption); the Containerfile runs it over the staged image, `just isa-check` over the tree plus qemu Nehalem/Haswell.

```bash
./install-from-container --check && echo "up to date"
./build-container 44 --jobs 8
```

## Read more

- `doc_org/cmacs/build.org`
- `doc_org/cmacs/deps/index.org`
- `doc_org/cmacs/perf.org`
- `doc_org/cmacs/cmacs-upstream-changes.org`
