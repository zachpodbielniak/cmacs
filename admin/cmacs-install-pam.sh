#!/usr/bin/env bash
# cmacs-install-pam.sh --- install the gowl screen lock's PAM profile
#
# Copyright (C) 2026 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# `gowl-lock' and gowl's `screenlock' module ask PAM about the service
# "gowl".  The profile hands the question to the machine's own login
# stack, and distributions do not agree on what that is called:
#
#   etc/pam.d/gowl          includes system-auth       Fedora, RHEL, Arch
#   etc/pam.d/gowl.debian   includes common-auth and   Debian, Ubuntu,
#                           common-account             openSUSE
#
# An include that does not exist is an error, and PAM answers an error
# with a refusal: the wrong file locks the user out with the right
# password.  So this looks at which stack is really there.  Neither file
# grants anything by itself.
#
# An existing profile is the administrator's and is left alone, with one
# exception: a profile that is exactly the OTHER file above, on a machine
# that lacks what it includes.  Installs before 2026-12 put the
# system-auth one on Debian and Ubuntu; it cannot ever accept a password
# there, and nobody wrote it by hand.

set -o errexit
set -o nounset
set -o pipefail

usage () {
	cat <<'USAGE'
Usage: cmacs-install-pam.sh [OPTION]... DEST

Install the gowl screen lock's PAM profile as the file DEST, choosing the
variant that matches this machine's shared PAM stack.  An existing DEST
is kept, unless it is the unmodified variant that cannot work here.

Options:
  --pamdir DIR      look for the shared stack in DIR (default: /etc/pam.d)
  --os-release FILE read the distribution from FILE when DIR has neither
                    stack (default: /etc/os-release)
  -h, --help        show this help
  --license         show the license

Examples:
  # what `make install' does
  sudo admin/cmacs-install-pam.sh /etc/pam.d/gowl
  # into a staging directory, for the distribution of this machine
  admin/cmacs-install-pam.sh /build/stage/etc/pam.d/gowl
USAGE
}

license () {
	echo 'cmacs-install-pam.sh is part of cmacs.'
	echo 'License: GNU AGPL version 3 or later <https://www.gnu.org/licenses/agpl.html>'
	echo 'This is free software: you are free to change and redistribute it.'
	echo 'There is NO WARRANTY, to the extent permitted by law.'
}

# pam_variant <pamdir> <os-release>
#
# Echo the name of the profile this machine wants: gowl or gowl.debian.
# The stack that exists decides; the distribution's name is only asked
# when neither does (a minimal container, a staging root).
pam_variant () {
	if [[ $# -ne 2 ]]
	then
		# shellcheck disable=SC2016  # literal backticks
		echo '`pam_variant()` requires 2 positional arguments' >&2
		echo 'pam_variant <pamdir> <os-release>' >&2
		exit 2
	fi

	local pamdir="${1}"
	local os_release="${2}"
	local ids=""

	if [[ -e "${pamdir}/system-auth" ]]
	then
		echo 'gowl'
		return 0
	fi
	if [[ -e "${pamdir}/common-auth" ]]
	then
		echo 'gowl.debian'
		return 0
	fi

	if [[ -r "${os_release}" ]]
	then
		ids="$(sed -n -E 's/^ID(_LIKE)?=//p' "${os_release}" \
			| tr -d "\"'" | tr '\n' ' ')"
	fi
	case " ${ids} " in
		*' debian '*|*' ubuntu '*|*' suse '*|*' opensuse'*)
			echo 'gowl.debian'
			;;
		*' fedora '*|*' rhel '*|*' centos '*|*' arch '*|*' archarm '*)
			echo 'gowl'
			;;
		*)
			echo "cmacs: no system-auth or common-auth in ${pamdir}, and" \
			     "distribution '${ids% }' is not one this knows." >&2
			echo 'cmacs: installing the system-auth profile; check it' \
			     'before locking the screen, or it will refuse you.' >&2
			echo 'gowl'
			;;
	esac
}

# pam_rules <file>
#
# The lines PAM acts on: no comments, no blank lines, runs of blanks as
# one.  Two profiles with the same rules differ only in their comments.
pam_rules () {
	sed -E -e 's/#.*$//' -e 's/[[:space:]]+/ /g' -e 's/ $//' -e '/^ ?$/d' \
		"${1}"
}

# pam_missing_include <file> <pamdir>
#
# True when FILE includes something PAMDIR does not have.
pam_missing_include () {
	local name

	while IFS= read -r name
	do
		if [[ ! -e "${2}/${name}" ]]
		then
			return 0
		fi
	done < <(pam_rules "${1}" \
		| sed -n -E 's/^[a-z]+ (include|substack) ([^ ]+)$/\2/p')
	return 1
}

main () {
	local pamdir='/etc/pam.d'
	local os_release='/etc/os-release'
	local dest=""
	local srcdir
	local variant
	local other='gowl.debian'
	local verb='installed'

	while [[ $# -gt 0 ]]
	do
		case "${1}" in
			-h|--help) usage; return 0 ;;
			--license) license; return 0 ;;
			--pamdir|--os-release)
				if [[ $# -lt 2 ]]
				then
					echo "cmacs-install-pam: ${1} needs a value" >&2
					return 2
				fi
				if [[ "${1}" == '--pamdir' ]]
				then
					pamdir="${2}"
				else
					os_release="${2}"
				fi
				shift 2
				;;
			-*)
				echo "cmacs-install-pam: unknown option: ${1}" >&2
				usage >&2
				return 2
				;;
			*)
				dest="${1}"
				shift
				;;
		esac
	done
	if [[ -z "${dest}" ]]
	then
		usage >&2
		return 2
	fi

	srcdir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../etc/pam.d" >/dev/null && pwd)"
	variant="$(pam_variant "${pamdir}" "${os_release}")"
	if [[ "${variant}" == 'gowl.debian' ]]
	then
		other='gowl'
	fi

	if [[ -e "${dest}" || -L "${dest}" ]]
	then
		if [[ -f "${dest}" && ! -L "${dest}" ]] \
			&& [[ "$(pam_rules "${dest}")" == "$(pam_rules "${srcdir}/${other}")" ]] \
			&& pam_missing_include "${dest}" "${pamdir}" \
			&& ! pam_missing_include "${srcdir}/${variant}" "${pamdir}"
		then
			verb='replaced the unusable'
		else
			echo "cmacs: PAM profile ${dest} already present, leaving it"
			return 0
		fi
	fi

	mkdir -p -- "$(dirname -- "${dest}")"
	install -m 0644 -- "${srcdir}/${variant}" "${dest}"
	echo "cmacs: ${verb} gowl PAM profile (${variant}) -> ${dest}"
}

main "$@"
