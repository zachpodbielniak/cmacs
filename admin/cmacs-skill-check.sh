#!/usr/bin/env bash
# cmacs-skill-check.sh --- validate an agent skill bundle (skills/cmacs).
#
# Copyright (C) 2026 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# The same rules agent-skills' validate-skills.sh applies, for the one
# bundle this tree owns:
#
#   - SKILL.md opens with YAML frontmatter on line one, with a nonempty
#     `name' equal to the bundle directory and a nonempty `description';
#   - every relative Markdown link in every .md file resolves.  Links are
#     bundle-internal only: the bundle is copied to ~/.agents/skills, so
#     repo paths (doc_org/..., lisp/cmacs/...) are written as code spans,
#     never as links that would dangle in the installed copy;
#   - every reference and template is linked from somewhere, so nothing
#     ships that an agent can never find;
#   - size guidance (SKILL.md 500, references 200, scripts 300,
#     templates 100 lines) -- warnings, not errors;
#   - every shell script in the bundle is ShellCheck-clean.
#
# Exit 0 when clean (warnings allowed), 1 on any error.

set -o nounset
set -o pipefail
shopt -s nullglob globstar

usage () {
	cat <<'HELP'
Usage: admin/cmacs-skill-check.sh [BUNDLE_DIR]
       admin/cmacs-skill-check.sh -h|--help|--license

Validate an agent skill bundle (default: skills/cmacs).

Examples:
  admin/cmacs-skill-check.sh
  admin/cmacs-skill-check.sh skills/cmacs
  make check-skill
  just check-skill
HELP
}

case "${1:-}" in
	-h|--help) usage; exit 0 ;;
	--license)
		echo 'cmacs-skill-check.sh -- AGPL-3.0-or-later, see <https://www.gnu.org/licenses/>.'
		exit 0 ;;
esac

bundle="${1:-skills/cmacs}"
bundle="${bundle%/}"
errors=0
warnings=0

err () {
	printf 'ERROR: %s\n' "$*" >&2
	errors=$((errors + 1))
}

warn () {
	printf 'WARN:  %s\n' "$*" >&2
	warnings=$((warnings + 1))
}

if [[ ! -f "${bundle}/SKILL.md" ]]
then
	err "${bundle}/SKILL.md does not exist"
	exit 1
fi

# ---- frontmatter -------------------------------------------------------------

skill_md="${bundle}/SKILL.md"
if [[ "$(head -n 1 -- "${skill_md}")" != '---' ]]
then
	err "${skill_md}: frontmatter must start on line 1 with ---"
fi
# The block between the first two --- lines.
front="$(awk 'NR==1 && $0=="---" {f=1; next} f && $0=="---" {exit} f {print}' "${skill_md}")"
name="$(sed -n 's/^name:[[:space:]]*//p' <<< "${front}" | head -n 1)"
want="$(basename -- "${bundle}")"
if [[ -z "${name}" ]]
then
	err "${skill_md}: frontmatter has no name"
elif [[ "${name}" != "${want}" ]]
then
	err "${skill_md}: name '${name}' does not match directory '${want}'"
elif [[ ! "${name}" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]
then
	err "${skill_md}: name '${name}' is not lowercase-kebab-case"
fi
# description is either inline or a folded/literal block (>, |).
desc="$(awk '/^description:/ {d=1; sub(/^description:[[:space:]]*[>|]?-?[[:space:]]*/, ""); if (length) print; next}
	d && /^[^[:space:]]/ {exit} d {print}' <<< "${front}" | tr -s '[:space:]' ' ')"
desc="${desc# }"
desc="${desc% }"
if [[ -z "${desc}" ]]
then
	err "${skill_md}: frontmatter has no description"
elif (( ${#desc} > 1024 ))
then
	err "${skill_md}: description is ${#desc} chars (max 1024)"
elif (( ${#desc} > 400 ))
then
	warn "${skill_md}: description is ${#desc} chars (aim for under 400)"
fi

# ---- sync point --------------------------------------------------------------

# SKILL.md records the commit the skill was last checked against, so
# admin/cmacs-skill-drift.sh can list what changed since.  It must be a
# full SHA and, when this is a git checkout, a commit on HEAD's history:
# a stamp from an unmerged branch would diff against the wrong base.
synced="$(sed -n 's/^synced-to:[[:space:]]*//p' -- "${skill_md}" | head -n 1)"
if [[ -z "${synced}" ]]
then
	err "${skill_md}: no 'synced-to: SHA' line (see admin/cmacs-skill-drift.sh --stamp)"
elif [[ ! "${synced}" =~ ^[0-9a-f]{40}$ ]]
then
	err "${skill_md}: synced-to '${synced}' is not a full 40-character SHA"
elif git -C "${bundle}" rev-parse --git-dir >/dev/null 2>&1
then
	if ! git -C "${bundle}" merge-base --is-ancestor "${synced}" HEAD 2>/dev/null
	then
		err "${skill_md}: synced-to ${synced} is not a commit in HEAD's history"
	fi
fi

# ---- links -------------------------------------------------------------------

declare -A linked=()
for md in "${bundle}"/**/*.md
do
	dir="$(dirname -- "${md}")"
	# Inline links [text](target), minus URLs, anchors and mailto.
	while IFS= read -r target
	do
		target="${target%%#*}"
		[[ -z "${target}" ]] && continue
		case "${target}" in
			http://*|https://*|mailto:*) continue ;;
		esac
		resolved="$(realpath -m -- "${dir}/${target}")"
		if [[ ! -e "${resolved}" ]]
		then
			err "${md}: broken link -> ${target}"
		fi
		linked["${resolved}"]=1
	done < <(grep -oE '\]\([^) ]+\)' -- "${md}" | sed -E 's/^\]\(//; s/\)$//')
done

for res in "${bundle}"/references/* "${bundle}"/templates/* "${bundle}"/scripts/*
do
	if [[ -z "${linked[$(realpath -m -- "${res}")]:-}" ]]
	then
		err "${res}: not linked from any .md in the bundle"
	fi
done

# ---- sizes -------------------------------------------------------------------

check_size () {
	local file="${1}" max="${2}" lines
	lines="$(wc -l < "${file}")"
	if (( lines > max ))
	then
		warn "${file}: ${lines} lines (guidance ${max})"
	fi
}

check_size "${skill_md}" 500
for f in "${bundle}"/references/*; do check_size "${f}" 200; done
for f in "${bundle}"/scripts/*; do check_size "${f}" 300; done
for f in "${bundle}"/templates/*; do check_size "${f}" 100; done

# ---- shell -------------------------------------------------------------------

scripts=("${bundle}"/scripts/*.sh)
if (( ${#scripts[@]} > 0 ))
then
	if command -v shellcheck >/dev/null 2>&1
	then
		shellcheck -- "${scripts[@]}" || err "ShellCheck failed"
	else
		warn "shellcheck not on PATH; scripts not linted"
	fi
fi

printf '%s: %d error(s), %d warning(s)\n' "${bundle}" "${errors}" "${warnings}"
(( errors == 0 ))
