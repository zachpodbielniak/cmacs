#!/usr/bin/env bash
# cmacs-submodules.sh --- populate deps/, minus the copies nothing builds
#
# Copyright (C) 2026 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# `git submodule update --init --recursive' clones about 4 GB of nested
# copies that this tree never builds -- gsurf's and screensavers' own
# libregnum, libregnum's own cad-glib, and the crispy / yaml-glib /
# mcp-glib that every dep bundles and src/Makefile.in overrides with a
# *_DIR pointing at the canonical checkout.
#
# Skipping has to be a per-repository config setting, because
# `--recursive' cannot exclude a path below the top level.  That setting
# persists once written, which is why a bare `git submodule update' is
# correct on a machine where this has run and wrong on a fresh clone --
# CI, and a first `build-container', are exactly that.  So every caller
# runs this instead, and it is a plain script rather than a just recipe
# because neither of those has `just'.
#
# See doc_org/cmacs/build.org, "One Copy of Each Dependency".

set -euo pipefail

cd "$(dirname "$0")/.." || exit 1

# "<parent directory>=<submodule NAME as its parent's .gitmodules spells it>"
SKIP=(
	"deps/gsurf=deps/libregnum"
	"deps/screensavers=deps/libregnum"
	"deps/libregnum=deps/cad-glib"
	"deps/libregnum/deps/graylib=deps/raudio"
	"deps/gsurf=deps/crispy"
	"deps/libregnum=deps/crispy"
	"deps/libregnum=deps/mcp-glib"
	"deps/libregnum=deps/yaml-glib"
	"deps/podomation=deps/bacon"
	"deps/podomation=deps/crispy"
	"deps/podomation=deps/mcp-glib"
	"deps/podomation=deps/yaml-glib"
	"deps/podomation/deps/ai-glib=deps/yaml-glib"
	"deps/ai-glib=deps/yaml-glib"
	"deps/libre-query-language=deps/yaml-glib"
	"deps/clawtilla/deps/libreclaw=deps/yaml-glib"
	"deps/clawtilla/deps/libreclaw=deps/mcp-glib"
	# libreclaw's encrypted Matrix channel, opt-in (MATRIX_GLIB=1) and only
	# ever linked into its own executable: its SQLCipher would shadow the
	# SQLite cmacs uses.  liblc, which cmacs links, never refers to it.
	"deps/clawtilla/deps/libreclaw=deps/matrix-glib"
	"deps/clawtilla/deps/libreclaw/deps/podomation=deps/crispy"
	"deps/clawtilla/deps/libreclaw/deps/podomation=deps/yaml-glib"
	"deps/clawtilla/deps/libreclaw/deps/podomation=deps/mcp-glib"
	"deps/clawtilla/deps/libreclaw/deps/ai-glib=deps/yaml-glib"
	# ai-glib vendors mcp-glib since 278cfa4 (its MCP control servers).
	# src/Makefile.in hands the one ai-glib it builds MCP_GLIB_DIR, and
	# none of the nested ai-glib copies is built at all.
	"deps/ai-glib=deps/mcp-glib"
	"deps/podomation/deps/ai-glib=deps/mcp-glib"
	"deps/clawtilla/deps/libreclaw/deps/ai-glib=deps/mcp-glib"
	"deps/clawtilla/deps/libreclaw/deps/podomation/deps/ai-glib=deps/mcp-glib"
	# gowl, gsurf and bacon compile crispy's and yaml-glib's SOURCES into
	# their own archives.  They now take CRISPY_DIR / YAMLGLIB_DIR /
	# MCP_GLIB_DIR as build arguments and src/Makefile.in points every one
	# at the canonical checkout, so their bundled copies are dead weight
	# here -- and a standalone clone of any of them still defaults to its
	# own submodule.
	"deps/gowl=deps/crispy"
	"deps/gowl=deps/yaml-glib"
	"deps/gowl=deps/mcp-glib"
	"deps/gsurf=deps/yaml-glib"
	"deps/gsurf=deps/mcp-glib"
	"deps/bacon=deps/crispy"
	"deps/bacon=deps/yaml-glib"
	"deps/podomation/deps/bacon=deps/crispy"
	"deps/podomation/deps/bacon=deps/yaml-glib"
	# lattice is a program of its own (src/Makefile.in) and builds with the
	# versions it pins, not ours.  These are what it does not build: the AI
	# features are off, and it hands its own orm-glib to matrix-glib.
	"deps/lattice=deps/ai-glib"
	# only its Android build: elsewhere LuaJIT is the system's
	"deps/lattice=deps/luajit"
	"deps/lattice/deps/libre-query-language=deps/yaml-glib"
	"deps/lattice/deps/matrix-glib=deps/orm-glib"
	# freetype's meson subproject.  cad-glib builds freetype through
	# cmake and by compiling sources directly, and never names dlg.
	"deps/cad-glib/deps/solvespace/extlib/freetype=dlg"
)

# A URL change in .gitmodules does NOT reach an already-cloned submodule:
# git uses the URL cached in .git/config when it was first initialised,
# and the failure then reads as a stale pin rather than a stale URL.
git submodule sync --recursive >/dev/null

# Level by level, NOT `git submodule update --init --recursive'.
#
# A skip is per-repository config, so it can only be written once its
# PARENT is checked out -- and a parent three levels down does not exist
# until an earlier pass cloned it.  `--recursive' does the whole tree in
# one call and gives no opportunity to configure a repository that is
# about to be created, so the deep skips silently did nothing on a fresh
# clone: six checkouts nobody builds came down anyway, while an already
# populated tree looked correct because the config had persisted from
# when those directories did exist.
#
# So: configure a repository, update only its immediate submodules, then
# descend into whatever that produced.
queue=("")

while [ ${#queue[@]} -gt 0 ]; do
	repo=${queue[0]}
	queue=("${queue[@]:1}")
	dir=${repo:-.}

	for entry in "${SKIP[@]}"; do
		parent=${entry%%=*}
		name=${entry#*=}
		if [ "$parent" = "$repo" ]; then
			# `update none' also freezes a copy cloned before its skip: it
			# stays at whatever commit it had while the parent's pointer
			# moves on, and every `git status' up the chain then reports
			# the parent as "modified content".  Nothing builds these, so
			# drop the worktree; a deinited submodule reads as clean.
			# This runs BEFORE the config below: deinit deletes the whole
			# submodule.<name> section, and the update --init further down
			# would otherwise clone the copy straight back.
			# deinit needs -f for exactly the stale case (it counts a
			# commit other than the recorded one as a local change), so
			# guard it ourselves: keep any copy with uncommitted edits or
			# a HEAD that no remote branch contains.
			sub="$dir/$name"
			if [ -e "$sub/.git" ]; then
				if [ -z "$(git -C "$sub" status --porcelain --untracked-files=no)" ] \
					&& [ -n "$(git -C "$sub" branch -r --contains HEAD 2>/dev/null)" ]
				then
					git -C "$dir" submodule deinit -q -f -- "$name"
				else
					echo "warning: kept $sub (uncommitted or unpushed work)" >&2
				fi
			fi
			git -C "$dir" config "submodule.$name.update" none
			# `update none' does not stop FETCH recursion.  git fetches any
			# submodule whose pointer an incoming commit moves, as long as its
			# gitdir is present in .git/modules -- and a copy cloned before its
			# skip keeps that gitdir.  Where the leftover has submodules of its
			# own, their worktrees are gone too, and the fetch dies on `cannot
			# chdir'.  This makes a plain `git pull' safe once the script ran.
			git -C "$dir" config "submodule.$name.fetchRecurseSubmodules" false
		fi
	done

	# Finish checkouts an interrupted run left undone.  git clones every
	# submodule before it checks any out, and a later `update' skips one
	# whose HEAD already equals the pinned commit -- which a fresh clone's
	# does whenever the pin is the tip of the default branch.  It then
	# stays empty for good while `git submodule status' looks clean.
	# No index and nothing but .git means there is no work to lose.
	while read -r path; do
		[ -n "$path" ] || continue
		sub="$dir/$path"
		[ -e "$sub/.git" ] || continue
		gitdir=$(git -C "$sub" rev-parse --absolute-git-dir) || continue
		if [ ! -e "$gitdir/index" ] \
			&& [ -z "$(find "$sub" -mindepth 1 -maxdepth 1 ! -name .git)" ]
		then
			echo "Restoring unfinished checkout of $sub"
			git -C "$sub" reset -q --hard HEAD
		fi
	done < <(git config -f "$dir/.gitmodules" \
	           --get-regexp '^submodule\..*\.path$' 2>/dev/null \
	         | awk '{print $2}')

	# No recursion on the fetch this update runs inside each child: it
	# reaches the child's skipped copies before the loop above has
	# configured that child, which on a tree predating a skip is the
	# first run.  -c travels to the child processes.
	git -C "$dir" -c fetch.recurseSubmodules=false submodule update --init

	# Descend into the ones that are now checked out.  A skipped
	# submodule has no .git and is simply not followed.
	while read -r path; do
		[ -n "$path" ] || continue
		child=${repo:+$repo/}$path
		[ -e "$child/.git" ] || continue
		queue+=("$child")
	done < <(git config -f "$dir/.gitmodules" \
	           --get-regexp '^submodule\..*\.path$' 2>/dev/null \
	         | awk '{print $2}')
done
