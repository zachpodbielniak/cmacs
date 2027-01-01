# cmacs container image.
#
# One recipe, three distro families.  build-container picks the base
# image and passes CMACS_DISTRO; everything after the package install
# is identical, because it is all `make'.
#
#   ./build-container 44        Fedora 44   (the default)
#   ./build-container 24.04     Ubuntu 24.04
#   ./build-container 26.04     Ubuntu 26.04
#   ./build-container arch      Arch Linux
#
# The image is a scratch stage holding only /usr and /etc, so a
# consumer installs it by copying:
#
#   cp -a /mnt-cmacs/usr/. /usr/   (immutablue does exactly this)
#   ./install-from-container       (does it for a running system)
#
# Which is the point of building for several distros centrally: a
# two-core Arch box takes hours to build cmacs and seconds to unpack
# it.
#
# CMACS_DISTRO selects the package manager and the wlroots strategy.
# CMACS_RELEASE is the distro version, used only for the image's
# release marker.
#
# gowl builds against wlroots 0.19 or 0.20 (newest present wins; 0.20
# adds per-window screencast capture).  Fedora 44+, Arch and Ubuntu
# 26.04 all carry one of those.  Ubuntu 24.04 ships 0.17, so the
# builder compiles the Wayland stack from source -- see the
# wlroots-from-source stage below.
ARG BASE_IMAGE=registry.fedoraproject.org/fedora:44
FROM ${BASE_IMAGE} AS builder
ARG CMACS_DISTRO=fedora
ARG CMACS_RELEASE=44

# ---------------------------------------------------------------------
# Default voice + STT model bundled into the image.  Override at build
# time with --build-arg to swap languages/sizes, e.g.
#
#   build-container --build-arg WHISPER_MODEL_NAME=ggml-small.en.bin \
#                   --build-arg PIPER_VOICE_NAME=en_GB-alba-medium.onnx \
#                   --build-arg PIPER_VOICE_DIR=en/en_GB/alba/medium
#
# Models land in /usr/share/cmacs/{whisper-models,piper-voices}/ in
# the staged image; cmacs-whisper.el and cmacs-piper.el's search
# paths pick them up automatically (user dir under ~/.local/share/
# wins if both exist).  Total cost in the image: ~210 MB for the
# defaults below.
# ---------------------------------------------------------------------
# Build parallelism.  Defaults to every core, which is right for a big
# machine and wrong for two other cases:
#
#   * Several images built at once.  Emacs's ahead-of-time native
#     compilation runs one gcc per Lisp file, so -j24 across five
#     concurrent builds is 120 compilers -- which OOMs a 121 GB host and
#     takes every build down with it, reported only as
#     "container exited on killed".
#   * A small machine.  native-comp is memory-hungry per job, so a
#     4-core box with 8 GB wants -j2, not -j4.
#
# build-container exposes this as --jobs N.
ARG CMACS_JOBS=

# Ubuntu only: an archive mirror to use instead of archive.ubuntu.com
# and security.ubuntu.com, e.g.
#   http://mirror.math.princeton.edu/pub/ubuntu
# Empty (the default) leaves the base image's sources alone.  When
# Canonical's servers are unreachable the whole image fails at its
# first `apt-get update', so this is the way past an outage.
# build-container exposes it as UBUNTU_MIRROR=.
ARG UBUNTU_MIRROR=

ARG WHISPER_MODEL_NAME=ggml-base.en.bin
ARG WHISPER_MODEL_URL=https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en.bin
ARG PIPER_VOICE_NAME=en_US-amy-low.onnx
ARG PIPER_VOICE_DIR=en/en_US/amy/low
ARG PIPER_VOICE_BASE_URL=https://huggingface.co/rhasspy/piper-voices/resolve/main

# ---------------------------------------------------------------------
# Package-manager download tuning.
#
# Its own layer, ahead of every install, because the follow-up calls
# need it too: Ubuntu installs again for the from-source Wayland stack
# and Arch installs again for wlroots, and a --setopt on one command
# line would miss both.
#
# Fedora is where the win is.  dnf ships max_parallel_downloads=3 and
# documents 20 as the ceiling.  Measured on this image's own 84-package
# list, download-only, cold container, alternating to rule out CDN
# warming: 61-99s at 3 against a repeatable 35s at 20.  Appending to
# dnf.conf is safe because the shipped file is a single [main] section.
#
# Arch is NOT a win and the number here is not doing the work.  pacman
# has shipped ParallelDownloads = 5 uncommented since 6.x, so it already
# parallelises; the same 84-package measurement gave 33s and 50s at 5
# against 38s and 28s at 10, i.e. the run-to-run variance is bigger than
# the setting.  The line stays only so the build does not inherit
# whatever a future base image happens to default to.
#
# Debian/Ubuntu get nothing here because apt HAS no equivalent knob: it
# queues per host, not per package, so concurrency is however many
# distinct mirror hosts the sources list names, and Queue-Mode can only
# make that worse.  The two settings that would have helped are already
# on in the official images -- docker-no-languages sets
# Acquire::Languages "none" and docker-gzip-indexes keeps the indices
# compressed -- so anything added here would be cargo cult.
# ---------------------------------------------------------------------
RUN set -eux; \
    case "${CMACS_DISTRO}" in \
    fedora) \
        echo 'max_parallel_downloads=20' >> /etc/dnf/dnf.conf; \
        ;; \
    arch) \
        if grep -qE '^[[:space:]]*#?[[:space:]]*ParallelDownloads' \
                /etc/pacman.conf; then \
            sed -i -E 's|^[[:space:]]*#?[[:space:]]*ParallelDownloads[[:space:]]*=.*|ParallelDownloads = 10|' \
                /etc/pacman.conf; \
        else \
            sed -i '0,/^\[options\]/s//[options]\nParallelDownloads = 10/' \
                /etc/pacman.conf; \
        fi; \
        grep -nE '^ParallelDownloads' /etc/pacman.conf; \
        ;; \
    esac

# ---------------------------------------------------------------------
# System build dependencies.
#
# Spelled out per distro rather than deferred to ./install-deps: a
# container needs things a developer's machine already has (curl, git,
# ca-certificates) and does not want things a developer does (the
# ImageMagick/GJS/LuaJIT extras).  install-deps stays the source of
# truth for a *host* install -- `make deps-list' prints exactly what it
# would put there.
#
# wlroots: gowl builds against 0.19 or 0.20, newest present wins.
# Fedora's wlroots-devel is the right name on every release (0.20 on
# 44+, 0.19 on 42/43).  Arch versions the package (wlroots0.20).
# Ubuntu versions it too (libwlroots-0.19-dev on 26.04) but 24.04 has
# only 0.17, handled further down.
#
# Every Debian-side install after the main one is OPPORTUNISTIC: the
# package may not exist on this release, and failure is swallowed with a
# NOTE.  That is what makes `--no-remove' (the apt_try wrapper) load
# bearing rather than tidy.  Without it apt is free to satisfy one of
# them by DELETING packages the main install already put there, and the
# `|| echo NOTE' hides that anything happened.
#
# 26.04 did exactly that: libmariadb-dev conflicts with the
# libmysqlclient-dev that libocct-data-exchange-dev pulls in through
# libvtk9-dev and libgdal-dev, so apt quietly removed six packages
# including the OCCT data-exchange headers.  cad-glib then failed on
# IGESControl_Reader.hxx six thousand log lines later, with nothing to
# say that a package we had installed was gone.
#
# MySQL is probed before it is asked for, too: on 26.04 the OCCT chain
# has already supplied default-libmysqlclient-dev (and mysqlclient.pc),
# so orm-glib is satisfied and requesting MariaDB only starts the fight.
#
# NOTE: no `#' comments inside the RUN below.  Continued lines are
# joined, so a comment would swallow the rest of the command.
# ---------------------------------------------------------------------
RUN set -eux; \
    case "${CMACS_DISTRO}" in \
    fedora) \
        dnf install -y \
            autoconf automake gcc gcc-c++ make pkgconf-pkg-config texinfo \
            which git \
            gnutls-devel ncurses-devel zlib-devel \
            gtk3-devel \
            webkit2gtk4.1-devel \
            libgccjit-devel \
            libXpm-devel libjpeg-turbo-devel giflib-devel libtiff-devel \
            librsvg2-devel libwebp-devel \
            libotf-devel m17n-lib-devel \
            jansson-devel \
            libtree-sitter-devel \
            glib2-devel gobject-introspection-devel \
            wlroots-devel wayland-devel wayland-protocols-devel \
            libinput-devel libxkbcommon-devel pango-devel cairo-devel \
            libdecor-devel libdrm-devel pixman-devel \
            libeis-devel \
            libxcb-devel xcb-util-wm-devel \
            libyaml-devel json-glib-devel libdex-devel \
            libzip-devel libxml2-devel \
            libzstd-devel xz-devel bzip2-devel systemd-devel libffi-devel \
            sqlcipher-devel cargo rust libsecret-devel cmark-devel \
            gtk4-devel libadwaita-devel qrencode-devel zbar-devel \
            luajit-devel enchant2-devel \
            gdk-pixbuf2-devel \
            libsoup3-devel nettle-devel readline-devel \
            libetpan-devel sqlite-devel libpq-devel \
            cmark-devel \
            opencascade-devel \
            libssh2-devel libvirt-devel pam-devel \
            elfutils-devel elfutils-debuginfod-client-devel \
            gstreamer1-devel gstreamer1-plugins-base-devel \
            gstreamer1-plugins-good gstreamer1-plugins-bad-free-devel \
            gstreamer1-plugins-bad-free-extras gstreamer1-plugins-ugly-free \
            gstreamer1-libav \
            pipewire-devel pipewire-libs pulseaudio-libs-devel \
            cmake espeak-ng python3-pip \
            mesa-libGL-devel mesa-libEGL-devel openxr-devel openssl-devel fribidi-devel \
            libX11-devel libXrandr-devel libXcursor-devel \
            libXinerama-devel libXi-devel \
            ffmpeg-free wl-clipboard \
            poppler-utils \
            libacl-devel libattr-devel \
            libspnav-devel \
            libarchive-devel \
            mariadb-connector-c-devel \
            pipewire-gstreamer onnxruntime-devel \
            curl \
        ; \
        dnf clean all; \
        ;; \
    ubuntu|debian) \
        export DEBIAN_FRONTEND=noninteractive; \
        if [ -n "${UBUNTU_MIRROR}" ]; then \
            sed -i -E "s#https?://(archive|security)\.ubuntu\.com/ubuntu/?#${UBUNTU_MIRROR%/}/#g" \
                /etc/apt/sources.list.d/*.sources /etc/apt/sources.list 2>/dev/null || true; \
        fi; \
        apt-get update; \
        apt-get install -y --no-install-recommends \
            autoconf automake gcc g++ make pkg-config texinfo \
            ca-certificates curl git \
            libgnutls28-dev libncurses-dev zlib1g-dev \
            libgtk-3-dev libwebkit2gtk-4.1-dev \
            libxpm-dev libjpeg-dev libgif-dev libtiff-dev \
            librsvg2-dev libwebp-dev \
            libotf-dev libm17n-dev \
            libjansson-dev \
            libtree-sitter-dev \
            libglib2.0-dev libgirepository1.0-dev \
            libwayland-dev libwayland-bin wayland-protocols \
            libinput-dev libxkbcommon-dev libpango1.0-dev libcairo2-dev \
            libdecor-0-dev libdrm-dev libpixman-1-dev \
            libei-dev \
            libxcb1-dev libxcb-icccm4-dev \
            libyaml-dev libjson-glib-dev \
            libzip-dev libxml2-dev \
            libzstd-dev liblzma-dev libbz2-dev libsystemd-dev libffi-dev \
            libsqlcipher-dev cargo rustc libsecret-1-dev libcmark-dev \
            libgtk-4-dev libadwaita-1-dev libqrencode-dev libzbar-dev \
            libluajit-5.1-dev libenchant-2-dev \
            libgdk-pixbuf-2.0-dev \
            libsoup-3.0-dev libreadline-dev \
            libetpan-dev libsqlite3-dev libpq-dev \
            libcmark-dev \
            libocct-foundation-dev libocct-modeling-data-dev \
            libocct-modeling-algorithms-dev libocct-data-exchange-dev \
            libeigen3-dev \
            libssh2-1-dev libvirt-dev libpam0g-dev nettle-dev \
            libdw-dev libelf-dev libdebuginfod-dev \
            libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
            gstreamer1.0-plugins-good gstreamer1.0-plugins-bad \
            gstreamer1.0-plugins-ugly gstreamer1.0-libav \
            libpipewire-0.3-dev libpulse-dev \
            cmake espeak-ng python3-pip python3-venv \
            libgl1-mesa-dev libegl1-mesa-dev libopenxr-dev libssl-dev libpng-dev libfribidi-dev \
            libx11-dev libxrandr-dev libxcursor-dev \
            libxinerama-dev libxi-dev \
            ffmpeg wl-clipboard \
            poppler-utils libglib2.0-bin \
            libacl1-dev libattr1-dev \
            meson ninja-build \
        ; \
        apt_try() { \
            apt-get install -y --no-install-recommends --no-remove "$@"; \
        }; \
        gcc_major="$(gcc -dumpversion | cut -d. -f1)"; \
        apt_try "libgccjit-${gcc_major}-dev" || apt_try libgccjit-dev; \
        apt_try libgirepository-2.0-dev \
            || echo "NOTE: no libgirepository-2.0-dev on this release"; \
        apt_try libdex-dev \
            || echo "NOTE: no libdex-dev on this release"; \
        if pkg-config --exists mysqlclient || pkg-config --exists libmariadb; \
        then \
            echo "NOTE: MySQL/MariaDB headers already present"; \
        else \
            apt_try default-libmysqlclient-dev || apt_try libmariadb-dev \
                || echo "NOTE: no MySQL/MariaDB dev package on this release"; \
        fi; \
        apt_try libspnav-dev \
            || echo "NOTE: no libspnav-dev; cmacs-spacemouse uses its built-in client"; \
        apt_try libarchive-dev \
            || echo "NOTE: no libarchive-dev; gowl-sticker (sticker zips) is skipped"; \
        apt_try gstreamer1.0-pipewire \
            || echo "NOTE: no gstreamer1.0-pipewire; cmacs-camera uses v4l2src"; \
        apt_try libonnxruntime-dev \
            || echo "NOTE: no libonnxruntime-dev; cmacs-handtrack builds without inference"; \
        for v in 0.20 0.19; do \
            apt_try "libwlroots-${v}-dev" && break; \
        done \
            || echo "NOTE: no wlroots >= 0.19 packaged; building from source"; \
        ;; \
    arch) \
        pacman -Syu --noconfirm --needed \
            autoconf automake gcc make pkgconf texinfo \
            which git curl \
            gnutls ncurses zlib \
            gtk3 webkit2gtk-4.1 \
            libgccjit \
            libxpm libjpeg-turbo giflib libtiff librsvg libwebp \
            libotf m17n-lib \
            jansson \
            tree-sitter \
            glib2 gobject-introspection libgirepository \
            wayland wayland-protocols \
            libinput libxkbcommon pango cairo \
            libdecor pixman libei \
            libxcb xcb-util-wm \
            libyaml json-glib libdex \
            libzip libxml2 \
            zstd xz bzip2 systemd-libs libffi \
            sqlcipher rust libsecret cmark gtk4 libadwaita qrencode zbar \
            luajit enchant \
            gdk-pixbuf2 \
            libsoup3 nettle readline \
            libetpan sqlite postgresql-libs \
            cmark \
            opencascade eigen \
            libssh2 libvirt pam \
            elfutils debuginfod binutils \
            gstreamer gst-plugins-base gst-plugins-good gst-plugins-bad \
            gst-plugins-ugly gst-libav \
            pipewire libpulse \
            cmake espeak-ng python-pip \
            mesa libglvnd openxr openssl libpng fribidi \
            libx11 libxrandr libxcursor libxinerama libxi \
            ffmpeg wl-clipboard \
            poppler \
            acl attr \
            mariadb-libs \
        ; \
        pacman -S --noconfirm --needed wlroots0.20 \
            || pacman -S --noconfirm --needed wlroots0.19; \
        pacman -S --noconfirm --needed libspnav \
            || echo "NOTE: no libspnav; cmacs-spacemouse uses its built-in client"; \
        pacman -S --noconfirm --needed libarchive \
            || echo "NOTE: no libarchive; gowl-sticker (sticker zips) is skipped"; \
        pacman -S --noconfirm --needed gst-plugin-pipewire onnxruntime-cpu \
            || echo "NOTE: no pipewire GStreamer plugin / onnxruntime; camera uses v4l2src, handtrack builds without inference"; \
        pacman -Scc --noconfirm; \
        ;; \
    *) \
        echo "Unsupported CMACS_DISTRO: ${CMACS_DISTRO}" >&2; exit 1; \
        ;; \
    esac
# pipewire-devel + pulseaudio-libs-devel: cmacs-audio capture source
# (pipewiresrc preferred, pulsesrc fallback).  cmake: bundled
# whisper.cpp build.  git: cad-glib's Manifold kernel CMake clones its
# pinned Clipper2 via FetchContent (git clone); without it the configure
# dies with "could not find git for clone of clipper2-populate".
# espeak-ng: phonemiser used by piper-tts.
# libarchive: gowl-sticker, which imports and exports --with-cmacs-stickers
# zips.  Optional (the program is skipped without it), so the Debian and
# Arch branches install it opportunistically.
# libspnav: --with-cmacs-spacemouse reads spacenavd through it.  Optional
# (a built-in client of spacenavd's protocol covers its absence), so the
# Debian and Arch branches install it opportunistically.
# pipewire-gstreamer + onnxruntime: --with-cmacs-camera's PipeWire source
# and --with-cmacs-handtrack's inference.  Both optional (v4l2src from
# plugins-good still works; handtrack builds without inference), so the
# Debian and Arch branches install them opportunistically too.
# python3-pip: installs the piper-tts CLI in the later RUN step.
# opencascade: the OpenCASCADE B-rep kernel for --with-cmacs-cad.
# Fedora ships no opencascade.pc, so cad-glib probes it by header+library
# (deps/cad-glib/config.mk); without this package the image builds CAD
# mesh-only (Manifold CSG, no B-rep) and a stale host .pc leaking -lTKernel
# breaks the libregnum link.
# elfutils-devel + libdebuginfod: cintrospect's libdw DWARF reader.
# ffmpeg: the ffmpeg/ffprobe binaries the vidstudio Reel video
# source/exporter shell out to (video clips + mp4/gif export); Fedora's
# free build decodes/encodes the open codecs, swap in RPM Fusion ffmpeg
# for H.264 Main/High.  wl-clipboard: imgedit's clipboard fallback for
# GTK-less sessions (emacs --lrg / tty).
# mesa GL + the X11 input libs:
# raylib (via deps/libregnum/deps/graylib) needs these even when we
# run with FLAG_WINDOW_HIDDEN because raylib's InitWindow still
# initialises X11 to construct the offscreen GL context.
#
# libregnum's optional script backends: luajit (Lua) is here, python3-devel
# and gjs-devel are not, on purpose.  Emacs links libregnum whole, so with
# them it would not start on a machine without libgjs and this very minor
# version of libpython.  `lrgldr' in the image runs games and mods in C,
# crispy and Lua; a build on your own machine (install-deps) has all four.
#
# Ubuntu's apt lines end in `|| echo NOTE' for the handful of packages
# that exist on some releases and not others (libdex-dev arrived in
# 24.10, libgirepository-2.0-dev later still).  A hard failure there
# would make the whole image unbuildable on the older LTS for want of
# an optional subsystem.

# ---------------------------------------------------------------------
# The Wayland stack, from source, when the distro's is too old.
#
# gowl needs wlroots >= 0.19; Ubuntu 24.04 (noble) ships 0.17.  The
# build lives in admin/cmacs-build-wayland.sh -- shared with
# `just distrobox', so the two cannot drift -- and its header carries the
# two silent traps (multiarch libdir, staging only the libdir).  It is a
# no-op wherever pkg-config already finds wlroots 0.19/0.20.
#
# Only that one script is copied here, ahead of the tree, so this slow
# layer stays cached across source edits.
#
# The one standing caveat on Ubuntu 24.04 is that a later `apt upgrade'
# of libwayland-server0 repoints the soname symlink back at the distro's
# build; re-running install-from-container puts it right.  It
# says so.
# ---------------------------------------------------------------------
ARG WAYLAND_VERSION=1.23.1
ARG WAYLAND_PROTOCOLS_VERSION=1.41
ARG PIXMAN_VERSION=pixman-0.44.2
ARG WLROOTS_VERSION=0.19

COPY admin/cmacs-build-wayland.sh /build/cmacs-build-wayland.sh
RUN /build/cmacs-build-wayland.sh --stage /build/stage \
    && rm -f /build/cmacs-build-wayland.sh

COPY . /build/cmacs
WORKDIR /build/cmacs

# Remove .git pointer (submodule COPY artifact) and build bundled deps.
#
# Order matters, and now for two reasons.  ai-glib MUST come before
# podomation and libreclaw: both consume it through AI_GLIB_DIR, and
# with the build phase running -j a consumer must never be the thing
# that first produces it -- two sub-makes into one tree is the `ar'
# race that src/Makefile.in's cmacs-canonical-deps target exists to
# prevent.  ai-glib itself is built with GIR=1 so AiGlib-1.0.typelib
# lands in the system GI search path for downstream consumers
# (python-gi, gjs, the bacon `cmacsgi' builtin, etc.).
#
# Paths, not bare names: libreclaw is clawtilla's submodule now
# (deps/clawtilla/deps/libreclaw), and the old `[ -d ]' guard would have
# skipped it in silence -- an image quietly missing libreclaw.  A missing
# dep is a hard failure here instead.
#
# CANON_DIRS is the same one-copy rule src/Makefile.in applies: every dep
# that bundles crispy / yaml-glib / mcp-glib / podomation is pointed at
# the canonical checkout.  Without it these sub-makes reach for bundled
# copies that admin/cmacs-submodules.sh deliberately does not clone, and
# the build fails on a directory that is empty on purpose.  Both
# spellings are passed because the deps disagree (YAMLGLIB_DIR in gowl
# and bacon, YAML_GLIB_DIR in podomation, libreclaw and ai-glib); a make
# variable a given dep does not use is simply ignored.  PODOMATION_DIR
# was the one that got missed, and it cost the most: libreclaw went on
# building its own deps/podomation checkout -- the library AND all forty
# of its modules -- a second time, every image.
#
# Three phases rather than one `make clean all', because the build phase
# runs -j now and `make -j clean all' would run the clean CONCURRENTLY
# with the build it is supposed to precede:
#   1. clean every dep, serially;
#   2. build the shared archives -- crispy, yaml-glib, mcp-glib -- once
#      and serially, so that every consumer's sub-make into them is a
#      no-op.  This is the container's copy of cmacs-canonical-deps.
#      yaml-glib is here despite not being in the dep list below because
#      nothing else builds it first: it used to appear as a side effect
#      of whichever consumer reached it first, which under -j is two of
#      them at once.  Built, deliberately NOT installed -- yaml-glib is
#      only ever vendored statically, never found with pkg-config, and
#      installing it would let a later configure pick it up as a system
#      library instead;
#   3. build each dep under -j, then install it.  install stays serial:
#      it writes into a shared /usr.
#
# PREFIX=/usr goes on EVERY phase, not just the two that used to carry
# it.  A dep's .pc file is generated by the build, not by install, and
# make will not regenerate one that is already up to date -- so building
# a dep once without PREFIX and once with it installs the FIRST spelling.
# That put `prefix=/usr/local' into /usr/lib64/pkgconfig/crispy.pc; every
# later pkg-config consumer then reported crispy as present and handed
# out -I/usr/local/include/crispy, and cad-glib failed on <crispy.h>
# thousands of lines later with nothing pointing at the cause.
#
# The find/rm below is a hermetic-build safety net: even though
# .containerignore excludes build artifacts, any *.elc/*.eln/native-lisp
# that leaks in from the COPYed working tree would otherwise be reused by
# the incremental `make' below (mtime trap) and shipped STALE — notably a
# tramp-compat.elc byte-compiled under an older Emacs version.  Deleting
# them forces a fresh compile under this image's Emacs.
RUN CANON_DIRS="CRISPY_DIR=/build/cmacs/deps/crispy \
      YAMLGLIB_DIR=/build/cmacs/deps/yaml-glib \
      YAML_GLIB_DIR=/build/cmacs/deps/yaml-glib \
      MCP_GLIB_DIR=/build/cmacs/deps/mcp-glib \
      BACON_DIR=/build/cmacs/deps/bacon \
      AI_GLIB_DIR=/build/cmacs/deps/ai-glib \
      PODOMATION_DIR=/build/cmacs/deps/podomation" \
    && CMACS_DEPS="deps/mcp-glib deps/crispy deps/bacon deps/gowl \
                   deps/ai-glib deps/podomation \
                   deps/clawtilla/deps/libreclaw" \
    && rm -f .git \
    && find . \( -name '*.elc' -o -name '*.eln' \) -delete \
    && rm -rf native-lisp src/*.pdmp deps/whisper.cpp/build \
    && for dep in deps/yaml-glib ${CMACS_DEPS}; do \
           [ -d "${dep}" ] \
               || { echo "FAILED: ${dep} is not checked out" >&2; exit 1; }; \
       done \
    && for dep in ${CMACS_DEPS}; do \
           make -C "${dep}" clean PREFIX=/usr ${CANON_DIRS} \
               || { echo "FAILED: clean ${dep}" >&2; exit 1; }; \
       done \
    && make -C deps/crispy lib PREFIX=/usr ${CANON_DIRS} \
           || { echo "FAILED: canonical crispy" >&2; exit 1; } \
    && make -C deps/yaml-glib clean DEBUG=0 PREFIX=/usr ${CANON_DIRS} \
           || { echo "FAILED: clean canonical yaml-glib" >&2; exit 1; } \
    && make -C deps/yaml-glib lib DEBUG=0 PREFIX=/usr ${CANON_DIRS} \
           || { echo "FAILED: canonical yaml-glib" >&2; exit 1; } \
    && make -C deps/mcp-glib PREFIX=/usr ${CANON_DIRS} \
           || { echo "FAILED: canonical mcp-glib" >&2; exit 1; } \
    && for dep in ${CMACS_DEPS}; do \
           gir=""; \
           case "${dep}" in */ai-glib) gir="GIR=1";; esac; \
           make -C "${dep}" -j"${CMACS_JOBS:-$(nproc)}" all \
                PREFIX=/usr ${gir} ${CANON_DIRS} \
               || { echo "FAILED: build ${dep}" >&2; exit 1; }; \
           make -C "${dep}" install PREFIX=/usr ${gir} ${CANON_DIRS} \
               || { echo "FAILED: install ${dep}" >&2; exit 1; }; \
       done \
    && if ! command -v piper >/dev/null 2>&1; then \
           pip3 install --no-cache-dir piper-tts \
             || pip3 install --no-cache-dir --break-system-packages piper-tts \
             || echo "NOTE: piper-tts not installed; cmacs-piper needs it at runtime"; \
       fi \
    && ldconfig
# Piper (OHF-Voice piper1-GPL fork) ships as a Python package; the
# `piper` console-script is installed by pip.  deps/piper is kept as
# a submodule for reference / test fixtures but is not built from source.
#
# deps/whisper.cpp is NOT built here: the `make -j$(nproc)' below
# triggers its CMake build automatically as a prerequisite of the
# whisper .o files (via the $(CMACS_WHISPER_SHARED_LIB) rule in
# src/Makefile.in), with the flags that matter kept in one place: the
# CMake 4.x + GCC 16 standard workaround and, above all, ggml's CPU
# code built as runtime-selected backends (libggml-cpu-<level>.so)
# rather than -march=native for this builder.  An image built on an
# AVX-512 machine used to SIGILL on every CPU without AVX-512 (venture
# #274); `make install' ships every variant to /usr/lib*/cmacs and
# admin/cmacs-isa-check.sh below refuses an image that regresses.

# Pre-build cad-glib's vendored geometry kernels (Manifold + its
# FetchContent'd Clipper2, SolveSpace's libslvs + mimalloc) serially,
# BEFORE the big parallel `make' below.  Two reasons:
#   * Manifold's CMake clones Clipper2 with git (FetchContent); building
#     it here keeps that one-shot clone out of the parallel build.
#   * Running these nested CMake configures one at a time avoids the
#     compiler ABI-probe failures ("CMAKE_CXX_COMPILER not set, after
#     EnableLanguage") they hit when racing the oversubscribed
#     `make -j$(nproc)'.
# The archives are then already present when cad-glib's sub-make runs as
# a prerequisite of the cmacs link, so it just links them.
RUN make -C deps/cad-glib deps

# Both makes take -j, and the SECOND one is the one that matters.
#
# `all' leaves the Lisp alone; it is `install' that runs `make -C lisp
# all' and native-compiles ~1500 files.  With no -j on the install line
# that entire phase ran one file at a time -- the longest part of every
# image build, single-threaded, while 23 cores sat idle.  It looks like
# the C compile is the expensive half and it is not: 892 CC lines
# against 1496 ELC+ELN.
#
# Build cmacs.  --enable-cmacs-deps-debug builds the in-house deps at
# -O0 -g3 (DWARF) so gdb and runtime C self-introspection (cintrospect) can
# read their structs; this is our default.  Drop that one flag for a faster
# release-deps image.
RUN ./autogen.sh \
    && ./configure \
        --prefix=/usr \
        --with-pgtk \
        --with-cairo \
        --with-dbus \
        --with-harfbuzz \
        --with-modules \
        --with-native-compilation=aot \
        --with-tree-sitter \
        --with-sqlite3 \
        --with-rsvg \
        --with-jpeg \
        --with-png \
        --with-gif \
        --with-tiff \
        --with-webp \
        --with-xpm \
        --with-gpm=no \
        --with-xwidgets \
        --with-cmacs-glib \
        --with-cmacs-gi \
        --with-cmacs-crispy \
        --with-cmacs-bacon \
        --with-cmacs-gowl \
        --with-cmacs-podomation \
        --with-cmacs-libreclaw \
        --with-cmacs-ai \
        --with-cmacs-ai-brigade \
        --with-cmacs-org-ex \
        --with-cmacs-mcp \
        --with-cmacs-print \
        --with-cmacs-video \
        --with-cmacs-audio \
        --with-cmacs-whisper \
        --with-cmacs-piper \
        --with-cmacs-sherpa \
        --with-cmacs-cintrospect \
        --with-cmacs-libregnum \
        --with-cmacs-gnuseye \
        --with-cmacs-roamgraph \
        --with-cmacs-secondbrain \
        --with-cmacs-office \
        --with-cmacs-lrgscript \
        --with-cmacs-cad \
        --with-cmacs-screensaver \
        --with-cmacs-gsurf \
        --with-cmacs-gsurf-lrg \
        --with-cmacs-emacsctl \
        --with-cmacs-lrgterm \
        --with-cmacs-lrgvr \
        --with-cmacs-imgedit \
        --with-cmacs-vidstudio \
        --with-cmacs-transcode \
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
        --with-cmacs-libresearch \
        --enable-cmacs-cpatch \
        --enable-cmacs-deps-debug \
    && make -j"${CMACS_JOBS:-$(nproc)}" \
    && make -j"${CMACS_JOBS:-$(nproc)}" install DESTDIR=/build/stage \
    && admin/cmacs-isa-check.sh /build/stage/usr

# What the image needs of a library nothing else on the machine brings.
#
# Emacs and liblibregnum.so are linked with libcrispy.so.0, through cad-glib,
# which takes crispy from pkg-config: the deps step above installed it in the
# BUILDER's /usr, and without this it stays there.  Immutablue installs a
# crispy of its own and hid that; a plain machine got an Emacs that does not
# start.  In cmacs's private directory, which ld.so.conf.d/cmacs.conf names,
# so that it never replaces a crispy the system has.
#
# Then libregnum as installed: every program is there, finds its libraries
# and runs (cmacs-libregnum-check.sh).
RUN set -eux; \
    private="$(dirname "$(find /build/stage/usr -name 'libcmacs-api.so' | head -n 1)")"; \
    crispy="$(ldconfig -p | sed -n 's/.*libcrispy\.so\.0 .*=> //p' | head -n 1)"; \
    install -m 0755 "$(readlink -f "${crispy}")" "${private}/libcrispy.so.0"; \
    admin/cmacs-libregnum-check.sh /build/stage/usr

# ---------------------------------------------------------------------
# Register the cmacs API library path so bacon modules can find
# libcmacs-api.so, and stamp the image with what it was built from.
#
# The libdir is READ OFF the staged tree rather than hardcoded: Fedora
# and Arch install to /usr/lib64, Debian/Ubuntu to
# /usr/lib/x86_64-linux-gnu.  A wrong path here is silent -- ldconfig
# is happy to cache a directory that does not exist, and the failure
# only shows up much later as a bacon module that will not load.
#
# container-release is what install-from-container reads to refuse an image
# built for another distro.  It is also just useful: an unpacked /usr
# otherwise says nothing about where it came from.
# ---------------------------------------------------------------------
RUN set -eux; \
    libdir=""; \
    for d in /build/stage/usr/lib64/cmacs \
             /build/stage/usr/lib/*/cmacs \
             /build/stage/usr/lib/cmacs; do \
        if [ -d "$d" ]; then \
            libdir="${d#/build/stage}"; \
            break; \
        fi; \
    done; \
    if [ -z "$libdir" ]; then \
        echo "no staged cmacs libdir found" >&2; \
        find /build/stage/usr -name 'libcmacs-api.so*' >&2 || true; \
        exit 1; \
    fi; \
    echo "==> cmacs libdir: ${libdir}"; \
    mkdir -p /build/stage/etc/ld.so.conf.d; \
    echo "${libdir}" > /build/stage/etc/ld.so.conf.d/cmacs.conf; \
    mkdir -p /build/stage/usr/share/cmacs; \
    { \
        echo "distro=${CMACS_DISTRO}"; \
        echo "release=${CMACS_RELEASE}"; \
        echo "libdir=${libdir}"; \
        echo "arch=$(uname -m)"; \
        if [ -f /build/stage/.bundled-wayland ]; then \
            echo "bundled_wayland=yes"; \
        else \
            echo "bundled_wayland=no"; \
        fi; \
        echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; \
        echo "version=$(sed -n 's/^AC_INIT(\[GNU Emacs\], *\[\([^]]*\)\].*/\1/p' configure.ac | head -1)"; \
    } > /build/stage/usr/share/cmacs/container-release; \
    rm -f /build/stage/.bundled-wayland; \
    cat /build/stage/usr/share/cmacs/container-release

# Build and install cmacs-mcp stdio relay (MCP client support)
RUN make -C tools/cmacs-mcp clean all PREFIX=/usr \
    && make -C tools/cmacs-mcp install PREFIX=/usr DESTDIR=/build/stage

# Install Wayland session file
RUN ./install-wm PREFIX=/usr \
    && mkdir -p /build/stage/usr/share/wayland-sessions \
    && mv /usr/share/wayland-sessions/cmacs.desktop /build/stage/usr/share/wayland-sessions/

# ---------------------------------------------------------------------
# cmacs-print — "Print to cmacs" virtual printer.  Stages everything
# image consumers (immutablue, traditional installs) need to get the
# printer working out of the box.  All paths align with the helper
# scripts in cmacs/print/ so a non-container install via
# `make install-cmacs-printer` produces the same on-disk layout.
#
# Files staged:
#   /usr/lib/cups/backend/cmacs-print              — CUPS backend (0700)
#   /usr/share/cmacs-print/cmacs-print.ppd         — PPD (passthrough)
#   /usr/libexec/cmacs/cmacs-print-register        — first-boot helper
#   /usr/lib/systemd/system/cmacs-print-register.service
#   /usr/lib/systemd/user/cmacs-print-drain.path
#   /usr/lib/systemd/user/cmacs-print-drain.service
#   /usr/lib/systemd/system-preset/50-cmacs-print.preset
#   /usr/lib/systemd/user-preset/50-cmacs-print.preset
# ---------------------------------------------------------------------
RUN set -eux \
    # Discover the emacs version so we can hardcode the lisp dir into
    # the systemd user units (specifier expansion in path units is
    # limited to %U/%h/%t — there is no specifier for the emacs
    # version).
    && emacs_version="" \
    && for d in /build/stage/usr/share/emacs/*/; do \
           v="$(basename "$d")"; \
           if [ "$v" != "site-lisp" ]; then emacs_version="$v"; break; fi; \
       done \
    && [ -n "$emacs_version" ] \
    && lisp_dir="/usr/share/emacs/${emacs_version}/lisp" \
    # CUPS backend + PPD.
    && install -d -m 0755 /build/stage/usr/lib/cups/backend \
    && install -m 0700 cmacs/print/cmacs-print \
       /build/stage/usr/lib/cups/backend/cmacs-print \
    && install -d -m 0755 /build/stage/usr/share/cmacs-print \
    && install -m 0644 cmacs/print/cmacs-print.ppd \
       /build/stage/usr/share/cmacs-print/cmacs-print.ppd \
    # Registration helper.
    && install -d -m 0755 /build/stage/usr/libexec/cmacs \
    && install -m 0755 cmacs/print/cmacs-print-register \
       /build/stage/usr/libexec/cmacs/cmacs-print-register \
    # System unit: register printer at boot.
    && install -d -m 0755 /build/stage/usr/lib/systemd/system \
    && install -m 0644 cmacs/print/cmacs-print-register.service \
       /build/stage/usr/lib/systemd/system/cmacs-print-register.service \
    # User units: spool drainer.  Render the .in templates with absolute
    # paths and the systemd %U specifier (expanded per-user at runtime).
    && install -d -m 0755 /build/stage/usr/lib/systemd/user \
    && sed \
         -e 's|@SPOOL@|/tmp/cmacs-print-%U|g' \
         cmacs/print/cmacs-print-drain.path.in \
       > /build/stage/usr/lib/systemd/user/cmacs-print-drain.path \
    && sed \
         -e 's|@SPOOL@|/tmp/cmacs-print-%U|g' \
         -e 's|@CMACS@|/usr/bin/emacs|g' \
         -e "s|@LISP@|${lisp_dir}|g" \
         cmacs/print/cmacs-print-drain.service.in \
       > /build/stage/usr/lib/systemd/user/cmacs-print-drain.service \
    && chmod 0644 \
         /build/stage/usr/lib/systemd/user/cmacs-print-drain.path \
         /build/stage/usr/lib/systemd/user/cmacs-print-drain.service \
    # Presets: enable the registration service system-wide and the
    # drainer for every user on first login.
    && install -d -m 0755 /build/stage/usr/lib/systemd/system-preset \
    && install -m 0644 cmacs/print/50-cmacs-print.preset \
       /build/stage/usr/lib/systemd/system-preset/50-cmacs-print.preset \
    && install -d -m 0755 /build/stage/usr/lib/systemd/user-preset \
    && install -m 0644 cmacs/print/50-cmacs-print.preset \
       /build/stage/usr/lib/systemd/user-preset/50-cmacs-print.preset

# ---------------------------------------------------------------------
# cmacs-whisper + cmacs-piper: bundle the default English STT model
# and TTS voice into the image so the subsystems work out of the box
# on downstream images that copy /build/stage/usr/. into /usr/.
#
# Staged layout (FHS-compliant; models are data, not executables):
#   /usr/share/cmacs/whisper-models/${WHISPER_MODEL_NAME}
#   /usr/share/cmacs/piper-voices/${PIPER_VOICE_NAME}
#   /usr/share/cmacs/piper-voices/${PIPER_VOICE_NAME}.json
#
# User-installed models under ~/.local/share/cmacs/* take precedence
# over these (cmacs-whisper-models-search-path / -voices-search-path
# put the user dir first); these are the system-wide fallbacks.
#
# Override at build time with the ARGs at the top of the file.
# ---------------------------------------------------------------------
RUN install -d -m 0755 \
        /build/stage/usr/share/cmacs/whisper-models \
        /build/stage/usr/share/cmacs/piper-voices \
 && echo "==> Downloading whisper model: ${WHISPER_MODEL_NAME}" \
 && curl -fsSL -o "/build/stage/usr/share/cmacs/whisper-models/${WHISPER_MODEL_NAME}" \
        "${WHISPER_MODEL_URL}" \
 && echo "==> Downloading piper voice:   ${PIPER_VOICE_NAME}" \
 && curl -fsSL -o "/build/stage/usr/share/cmacs/piper-voices/${PIPER_VOICE_NAME}" \
        "${PIPER_VOICE_BASE_URL}/${PIPER_VOICE_DIR}/${PIPER_VOICE_NAME}" \
 && curl -fsSL -o "/build/stage/usr/share/cmacs/piper-voices/${PIPER_VOICE_NAME}.json" \
        "${PIPER_VOICE_BASE_URL}/${PIPER_VOICE_DIR}/${PIPER_VOICE_NAME}.json" \
 && chmod 0644 \
        "/build/stage/usr/share/cmacs/whisper-models/${WHISPER_MODEL_NAME}" \
        "/build/stage/usr/share/cmacs/piper-voices/${PIPER_VOICE_NAME}" \
        "/build/stage/usr/share/cmacs/piper-voices/${PIPER_VOICE_NAME}.json"

# ---------------------------------------------------------------------
# cmacs-sherpa / cmacs-speech: a small default set of sherpa-onnx
# models, so the components whisper and piper cannot serve work out of
# the box -- the voice activity detector, the wake-word spotter, live
# dictation words, and who-spoke-when.  ~160 MB unpacked after the
# streaming recognizer's fp32 duplicates are pruned.
#
# Staged layout, the system tree of the speech model store
# (cmacs-speech-system-models-directory):
#   /usr/share/cmacs/speech-models/sherpa/<id>/...
#
# The store under ~/.local/share/cmacs/speech-models/ is searched
# first.  CMACS_SPEECH_MODELS is a space-separated list of release
# URLs: a .tar.bz2 unpacks to its own <id>/ directory, a bare .onnx is
# placed in <id>/ named after the file.  Set it empty to ship none.
# ---------------------------------------------------------------------
ARG CMACS_SPEECH_MODELS="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01.tar.bz2 https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-streaming-zipformer-en-20M-2023-02-17.tar.bz2 https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2 https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx"
# Skipped when configure left sherpa out (no onnxruntime, e.g. Ubuntu
# 24.04): the models would be ~100 MB nothing can load.
RUN dest=/build/stage/usr/share/cmacs/speech-models/sherpa \
 && if ! grep -q '^#define HAVE_CMACS_SHERPA 1' src/config.h; then \
        echo "==> sherpa not compiled in; shipping no sherpa models"; \
        exit 0; \
    fi \
 && install -d -m 0755 "${dest}" \
 && for url in ${CMACS_SPEECH_MODELS}; do \
        file="${url##*/}"; \
        echo "==> Downloading speech model: ${file}"; \
        case "${file}" in \
            *.tar.bz2) \
                curl -fsSL "${url}" | tar -xj -C "${dest}" || exit 1 ;; \
            *.onnx) \
                install -d -m 0755 "${dest}/${file%.onnx}" \
                && curl -fsSL -o "${dest}/${file%.onnx}/${file}" "${url}" || exit 1 ;; \
            *) echo "unknown model archive: ${file}" >&2; exit 1 ;; \
        esac; \
    done \
 && find "${dest}" -path '*streaming-zipformer*' -name '*.onnx' ! -name '*int8*' -delete \
 && find "${dest}" \( -name test_wavs -o -name '*.sh' -o -name '*.py' \) -prune -exec rm -rf {} + \
 && find "${dest}" -type d -exec chmod 0755 {} + \
 && find "${dest}" -type f -exec chmod 0644 {} +

# ---------------------------------------------------------------------
# D-Bus session-bus activation file.  Stages
# /usr/share/dbus-1/services/org.cmacs.Editor.service so any client
# (file manager "Open With cmacs", gio open, GNOME shell search,
# external script) targeting org.cmacs.Editor when no cmacs is running
# causes dbus-daemon to launch `emacs --fg-daemon` (or the
# cmacs.service systemd user unit when present).
#
# This is what makes the cmacs D-Bus surface "just work" on downstream
# images that copy /build/stage/usr/. into /usr/.  Nothing else needs
# to run at first boot — dbus-daemon picks the file up automatically
# the next time a client sends to org.cmacs.Editor.
# ---------------------------------------------------------------------
RUN make install-cmacs-dbus-service \
        DESTDIR=/build/stage \
        prefix=/usr \
        bindir=/usr/bin \
        datadir=/usr/share \
        dbusservicedir=/usr/share/dbus-1/services

# Install interactive Org manual (core docs + embedded dependency docs).
# `make` already regenerates doc_org/cmacs/deps/ from each deps/<dep>/docs
# via the cmacs-deps-docs target, but run the sync explicitly here so the
# staged tree is guaranteed fresh regardless of make's incremental
# decisions.  doc_org/ is then copied wholesale into the emacs data dir;
# downstream images (immutablue) that copy /build/stage/usr/. into /usr
# pick the whole manual — deps docs included — up automatically.
RUN ./tools/sync-deps-docs.sh --quiet \
    && emacs_version="" \
    && for d in /build/stage/usr/share/emacs/*/; do \
           v="$(basename "$d")"; \
           if [ "$v" != "site-lisp" ]; then emacs_version="$v"; break; fi; \
       done \
    && if [ -n "${emacs_version}" ] && [ -d doc_org ]; then \
           cp -a doc_org "/build/stage/usr/share/emacs/${emacs_version}/doc_org"; \
       fi

# Scratch stage — only the built artifacts
FROM scratch
COPY --from=builder /build/stage /
