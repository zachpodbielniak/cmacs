#!/usr/bin/env bash
#
# install-skill.sh - install the /cmacs agent skill (and the skills the
# bundled deps ship) for Claude Code, Grok Build, OpenCode and Codex.
#
# Copyright (C) 2026 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# This follows ../agent-skills/scripts/install.sh: every skill bundle is
# COPIED (symlinks dereferenced) into $AGENTS_HOME/skills/<name>, which
# OpenCode and Codex read directly, and Claude Code / Grok Build get a
# per-skill link into that shared copy.  Anything an install would replace
# is moved under $AGENTS_HOME/.agent-skills-backups/, never deleted, and
# every bundle this script installed is recorded under
# $AGENTS_HOME/.agent-skills-state/skills/ so uninstall only removes what
# it owns.  SKILLS_LINK=1 links the shared entry to this checkout instead
# of copying, so edits are live (and break if the checkout moves).
#
# A dep skill whose shared entry is already a symlink into some OTHER
# checkout (podomation-dsl -> ~/source/projects/podomation/...) is left
# alone: that standalone checkout is usually newer than the submodule
# pin.  FORCE=1 replaces it anyway (archived, as always).

set -o errexit
set -o nounset
set -o pipefail
shopt -s nullglob

repo_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
shared_dir="$(realpath -m -- "${AGENTS_HOME:-${HOME}/.agents}")"
claude_dir="$(realpath -m -- "${CLAUDE_DIR:-${HOME}/.claude}")"
grok_dir="$(realpath -m -- "${GROK_DIR:-${HOME}/.grok}")"
state_dir="${shared_dir}/.agent-skills-state/skills"
backup_root="${shared_dir}/.agent-skills-backups"
skills_link="${SKILLS_LINK:-0}"
force="${FORCE:-0}"

usage () {
	cat <<'HELP'
Usage: skills/install-skill.sh <install|uninstall|list> [cmacs|all]
       skills/install-skill.sh -h|--help|--license

Install the /cmacs agent skill ("cmacs") or, with "all", /cmacs plus every
skill the bundled deps ship (gowl-msg, gowl-hop, gsurf, lql, tallow,
podomation-dsl, skill-libregnum, clawtilla).

  install    copy each bundle to $AGENTS_HOME/skills/<name> and link it
             into $CLAUDE_DIR/skills and $GROK_DIR/skills
  uninstall  remove the links and archive the shared copies this script
             installed (backups are kept)
  list       show where each bundle is installed and what links to it

Environment:
  AGENTS_HOME  shared skill root        (default ~/.agents)
  CLAUDE_DIR   Claude Code config dir   (default ~/.claude)
  GROK_DIR     Grok Build config dir    (default ~/.grok)
  SKILLS_LINK  1 = link the shared entry to this checkout instead of copying
  FORCE        1 = also replace a dep skill linked to another checkout

Examples:
  skills/install-skill.sh install                 # just /cmacs
  skills/install-skill.sh install all             # /cmacs + dep skills
  SKILLS_LINK=1 skills/install-skill.sh install   # live-edit /cmacs
  HOME=/tmp/h skills/install-skill.sh install all # sandbox preview
  skills/install-skill.sh list all
  skills/install-skill.sh uninstall all
  make install-skill   |  make install-skills  |  make uninstall-skills
HELP
}

show_license () {
	cat <<'LICENSE'
cmacs install-skill.sh
Copyright (C) 2026 Zach Podbielniak

This program is free software: you can redistribute it and/or modify it
under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or (at your
option) any later version.  See <https://www.gnu.org/licenses/>.
LICENSE
}

# ---- bundle discovery -------------------------------------------------------

skill_sources () {
	# Print "name<TAB>bundle-dir" for each selected bundle.  The name is
	# the bundle directory, which every skill here keeps equal to its
	# frontmatter name (check-skill enforces it for /cmacs).
	local selection="${1}" skill_md bundle
	printf 'cmacs\t%s\n' "${repo_dir}/skills/cmacs"
	[[ "${selection}" == all ]] || return 0
	for skill_md in "${repo_dir}"/deps/*/skills/*/SKILL.md \
		"${repo_dir}"/deps/clawtilla/data/skills/clawtilla/SKILL.md
	do
		bundle="$(dirname -- "${skill_md}")"
		printf '%s\t%s\n' "$(basename -- "${bundle}")" "${bundle}"
	done
}

# ---- helpers shared with agent-skills' installer ------------------------------

archive_entry () {
	# Move a collision outside every discovery root; never follow or
	# erase it.  A unique directory per entry keeps repeated archives.
	local entry="${1}" backup_dir
	if [[ -e "${entry}" || -L "${entry}" ]]
	then
		mkdir -p -- "${backup_root}"
		backup_dir="$(mktemp -d "${backup_root}/entry.XXXXXXXX")"
		mv -T -- "${entry}" "${backup_dir}/$(basename -- "${entry}")"
		printf '  ARCHIVE %s -> %s\n' "${entry}" "${backup_dir}"
	fi
}

matches_link () {
	# True when ENTRY is a symlink resolving to TARGET (dangling allowed).
	local entry="${1}" target="${2}"
	[[ -L "${entry}" && "$(readlink -m -- "${entry}")" == "$(realpath -m -- "${target}")" ]]
}

install_link () {
	# Publish ENTRY -> TARGET, archiving whatever was there first.  A
	# tool directory that already aliases the shared one needs no link.
	local entry="${1}" target="${2}"
	if [[ ! -L "${entry}" && "$(realpath -m -- "${entry}")" == "$(realpath -m -- "${target}")" ]]
	then
		return 0
	fi
	matches_link "${entry}" "${target}" && return 0
	mkdir -p -- "$(dirname -- "${entry}")"
	archive_entry "${entry}"
	ln -sT -- "${target}" "${entry}"
	printf '  LINK    %s -> %s\n' "${entry}" "${target}"
}

foreign_checkout () {
	# True when DEST is a symlink into a checkout other than SOURCE (and
	# other than this repo), i.e. a standalone clone the user maintains.
	local dest="${1}" source="${2}" resolved
	[[ -L "${dest}" ]] || return 1
	resolved="$(readlink -m -- "${dest}")"
	[[ "${resolved}" == "$(realpath -m -- "${source}")" ]] && return 1
	[[ "${resolved}" == "${repo_dir}/"* ]] && return 1
	[[ "${resolved}" == "${shared_dir}/"* ]] && return 1
	return 0
}

refuse_parents_in_repo () {
	# Writing through a destination parent that aliases this checkout
	# would rewrite the sources, so stop before touching anything.
	local parent resolved
	for parent in "${shared_dir}" "${shared_dir}/skills" "${state_dir}" \
		"${backup_root}" "${claude_dir}/skills" "${grok_dir}/skills"
	do
		resolved="$(realpath -m -- "${parent}")"
		if [[ "${resolved}" == "${repo_dir}" || "${resolved}" == "${repo_dir}/"* ]]
		then
			printf 'Refusing destination inside the repository: %s\n' "${parent}" >&2
			exit 1
		fi
	done
}

# ---- per-bundle actions ----------------------------------------------------

install_one () {
	local name="${1}" source="${2}"
	local dest="${shared_dir}/skills/${name}" stage entry

	if [[ ! -f "${source}/SKILL.md" ]]
	then
		printf '  SKIP    %s: %s/SKILL.md missing (submodule not checked out?)\n' \
			"${name}" "${source}" >&2
		return 0
	fi
	if [[ "${name}" != cmacs && "${force}" != 1 ]]
	then
		# The shared entry or a tool's own link may be the foreign one
		# (a tool link straight into a standalone clone, bypassing
		# ~/.agents); either way that clone is the user's choice.
		for entry in "${dest}" "${claude_dir}/skills/${name}" "${grok_dir}/skills/${name}"
		do
			if foreign_checkout "${entry}" "${source}"
			then
				printf '  KEEP    %s -> %s (another checkout; FORCE=1 replaces it)\n' \
					"${entry}" "$(readlink -- "${entry}")"
				return 0
			fi
		done
	fi

	mkdir -p -- "${shared_dir}/skills" "${state_dir}"
	if [[ "${skills_link}" == 1 ]]
	then
		if ! matches_link "${dest}" "${source}"
		then
			archive_entry "${dest}"
			ln -sT -- "${source}" "${dest}"
		fi
	else
		# Stage then swap, so a failed copy never leaves half a bundle.
		stage="$(mktemp -d "${shared_dir}/.cmacs-skill-stage.XXXXXXXX")"
		if ! cp -aL -- "${source}" "${stage}/${name}"
		then
			rm -rf -- "${stage}"
			printf 'copy of %s failed\n' "${source}" >&2
			return 1
		fi
		chmod -R u+rwX,go+rX -- "${stage}/${name}"
		archive_entry "${dest}"
		mv -T -- "${stage}/${name}" "${dest}"
		rmdir -- "${stage}"
	fi
	: > "${state_dir}/${name}"
	printf '  INSTALL %s\n' "${dest}"
	install_link "${claude_dir}/skills/${name}" "${dest}"
	install_link "${grok_dir}/skills/${name}" "${dest}"
}

uninstall_one () {
	local name="${1}" source="${2}"
	local dest="${shared_dir}/skills/${name}" link
	for link in "${claude_dir}/skills/${name}" "${grok_dir}/skills/${name}"
	do
		if matches_link "${link}" "${dest}" || matches_link "${link}" "${source}"
		then
			unlink -- "${link}"
			printf '  UNLINK  %s\n' "${link}"
		fi
	done
	# Only archive a shared entry this script recorded installing.
	if [[ -f "${state_dir}/${name}" ]]
	then
		archive_entry "${dest}"
		unlink -- "${state_dir}/${name}"
	fi
}

list_one () {
	local name="${1}" dest="${shared_dir}/skills/${1}" link
	if [[ -e "${dest}" || -L "${dest}" ]]
	then
		if [[ -L "${dest}" ]]
		then
			printf '%s -> %s\n' "${dest}" "$(readlink -- "${dest}")"
		else
			printf '%s\n' "${dest}"
		fi
	else
		printf '%s (not installed)\n' "${dest}"
	fi
	for link in "${claude_dir}/skills/${name}" "${grok_dir}/skills/${name}"
	do
		[[ -L "${link}" ]] && printf '  %s -> %s\n' "${link}" "$(readlink -- "${link}")"
	done
	return 0
}

# ---- main -----------------------------------------------------------------

main () {
	case "${1:-}" in
		-h|--help) usage; exit 0 ;;
		--license) show_license; exit 0 ;;
	esac
	if [[ $# -lt 1 || $# -gt 2 ]]
	then
		usage >&2
		exit 2
	fi

	local action="${1}"
	local selection="${2:-cmacs}"
	local name source

	if [[ ! "${action}" =~ ^(install|uninstall|list)$ || ! "${selection}" =~ ^(cmacs|all)$ ]]
	then
		usage >&2
		exit 2
	fi
	[[ "${action}" == list ]] || refuse_parents_in_repo

	while IFS=$'\t' read -r name source
	do
		case "${action}" in
			install)   install_one "${name}" "${source}" ;;
			uninstall) uninstall_one "${name}" "${source}" ;;
			list)      list_one "${name}" ;;
		esac
	done < <(skill_sources "${selection}")
}

main "$@"
