#!/usr/bin/env bash
# cmacs-skill-drift.sh --- what changed since the /cmacs skill was synced.
#
# Copyright (C) 2026 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# skills/cmacs/SKILL.md ends with a "synced-to: SHA" line: the commit
# whose source the skill was last checked against.  This script lists
# every commit and file changed since that commit, outside skills/ (the
# skill's own edits are not drift).  That list is what to update the skill
# for.  --stamp then moves the line to a new commit once the skill has
# been brought up to date.
#
# The stamp names the commit the skill was CHECKED AGAINST, not the commit
# that writes the stamp (a commit cannot name its own hash).  So the
# workflow is: update the skill for everything up to HEAD, then
# `--stamp` (HEAD by default), and commit the skill edits and the stamp
# together.  The next drift run starts from the HEAD you checked.

set -o errexit
set -o nounset
set -o pipefail

repo_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
skill_md="${repo_dir}/skills/cmacs/SKILL.md"

usage () {
	cat <<'HELP'
Usage: admin/cmacs-skill-drift.sh [--stat|--log|--diff] [-- PATH...]
       admin/cmacs-skill-drift.sh --stamp [REV]
       admin/cmacs-skill-drift.sh --since
       admin/cmacs-skill-drift.sh -h|--help|--license

Show what changed in the cmacs tree since the /cmacs skill was last
synced (the "synced-to:" commit at the end of skills/cmacs/SKILL.md).
Changes under skills/ are left out: they are the skill's own edits.

  (default)  commits since the sync point, then the changed files
  --log      commits only (oneline)
  --stat     changed files only (diffstat)
  --diff     the full diff, for reading feature by feature
  --since    print the sync-point SHA and stop
  --stamp    set the sync point to REV (default HEAD) and update
             synced-on; edit the skill first, then stamp, then commit

Examples:
  admin/cmacs-skill-drift.sh
  admin/cmacs-skill-drift.sh --log
  admin/cmacs-skill-drift.sh --diff -- lisp/cmacs/cmacs-gsurf-page.el
  admin/cmacs-skill-drift.sh --stamp
  git diff "$(admin/cmacs-skill-drift.sh --since)" -- doc_org/cmacs
  make skill-drift  |  just skill-drift
HELP
}

show_license () {
	cat <<'LICENSE'
cmacs-skill-drift.sh
Copyright (C) 2026 Zach Podbielniak

This program is free software: you can redistribute it and/or modify it
under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or (at your
option) any later version.  See <https://www.gnu.org/licenses/>.
LICENSE
}

synced_sha () {
	# The first "synced-to: SHA" line in SKILL.md, or exit 1 without one.
	local sha
	sha="$(sed -n 's/^synced-to:[[:space:]]*//p' -- "${skill_md}" | head -n 1)"
	if [[ ! "${sha}" =~ ^[0-9a-f]{40}$ ]]
	then
		printf '%s: no valid "synced-to: SHA" line\n' "${skill_md}" >&2
		exit 1
	fi
	if ! git -C "${repo_dir}" cat-file -e "${sha}^{commit}" 2>/dev/null
	then
		printf 'synced-to %s is not a commit in this repository\n' "${sha}" >&2
		exit 1
	fi
	printf '%s\n' "${sha}"
}

stamp () {
	# Rewrite the synced-to / synced-on lines for REV.
	local rev="${1:-HEAD}" sha day
	sha="$(git -C "${repo_dir}" rev-parse --verify "${rev}^{commit}")"
	day="$(git -C "${repo_dir}" show -s --format=%cs "${sha}")"
	if ! grep -q '^synced-to:' -- "${skill_md}"
	then
		printf '%s has no synced-to line to update\n' "${skill_md}" >&2
		exit 1
	fi
	sed -i -e "s/^synced-to:.*/synced-to: ${sha}/" \
		-e "s/^synced-on:.*/synced-on: ${day}/" -- "${skill_md}"
	printf 'synced-to: %s\nsynced-on: %s\n' "${sha}" "${day}"
}

main () {
	local mode="summary" since
	local -a paths=()

	while [[ $# -gt 0 ]]
	do
		case "${1}" in
			-h|--help) usage; exit 0 ;;
			--license) show_license; exit 0 ;;
			--stamp) shift; stamp "${1:-HEAD}"; exit 0 ;;
			--since) synced_sha; exit 0 ;;
			--log) mode="log" ;;
			--stat) mode="stat" ;;
			--diff) mode="diff" ;;
			--) shift; paths=("$@"); break ;;
			*) usage >&2; exit 2 ;;
		esac
		shift
	done

	since="$(synced_sha)"
	# Default scope: the whole tree minus the skill itself.
	if [[ ${#paths[@]} -eq 0 ]]
	then
		paths=(. ':(exclude)skills')
	fi

	cd -- "${repo_dir}" >/dev/null
	case "${mode}" in
		log)  git log --oneline --no-merges "${since}..HEAD" -- "${paths[@]}" ;;
		stat) git diff --stat=120 "${since}" HEAD -- "${paths[@]}" ;;
		diff) git diff "${since}" HEAD -- "${paths[@]}" ;;
		summary)
			printf 'Skill synced to %s (%s); HEAD is %s.\n\n' \
				"$(git rev-parse --short "${since}")" \
				"$(git show -s --format=%cs "${since}")" \
				"$(git rev-parse --short HEAD)"
			printf 'Commits since:\n'
			git log --oneline --no-merges "${since}..HEAD" -- "${paths[@]}"
			printf '\nFiles changed since:\n'
			git diff --stat=120 "${since}" HEAD -- "${paths[@]}"
			;;
	esac
}

main "$@"
