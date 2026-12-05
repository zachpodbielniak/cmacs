#!/usr/bin/env bash
#
# cmacs-probe.sh - read-only survey of the cmacs instances on this machine.
#
# Copyright (C) 2026 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Answers the first question an agent has: is cmacs running, is it the
# user's desktop (`--gowl'), which surfaces can reach it, and what was it
# built with.  Everything here only READS: the instance list over D-Bus,
# /proc for each pid's command line, the MCP sockets in $XDG_RUNTIME_DIR,
# and -- unless --no-eval -- one O(1) eval per instance,
# `(cmacs-compiled-features)', which returns a list built from a static
# C table.  Nothing larger is ever evaluated, because under --gowl an
# eval runs on the compositor thread and a slow one freezes the desktop.

set -o errexit
set -o nounset
set -o pipefail
shopt -s nullglob

usage () {
	cat <<'HELP'
Usage: cmacs-probe.sh [--no-eval] [--emacsctl PATH]
       cmacs-probe.sh -h|--help|--license

Read-only survey of running cmacs instances: pid, --gowl or not, MCP
socket, D-Bus name, and compiled-in features.

Options:
  --no-eval        do not evaluate anything in the editor (features omitted)
  --emacsctl PATH  emacsctl binary (default: emacsctl/cmacsctl on PATH,
                   else ./src/emacsctl)

Examples:
  bash scripts/cmacs-probe.sh            # from the skill directory
  bash scripts/cmacs-probe.sh --no-eval  # touch nothing in the editor
  bash ~/.agents/skills/cmacs/scripts/cmacs-probe.sh --emacsctl ~/source/projects/cmacs/src/emacsctl
HELP
}

find_emacsctl () {
	local candidate
	for candidate in emacsctl cmacsctl
	do
		if command -v "${candidate}" >/dev/null 2>&1
		then
			command -v "${candidate}"
			return 0
		fi
	done
	if [[ -x ./src/emacsctl ]]
	then
		printf '%s\n' ./src/emacsctl
		return 0
	fi
	return 1
}

describe_pid () {
	# Print the probe for one pid.  Never signals or writes anything.
	local ctl="${1}" pid="${2}" do_eval="${3}" cmdline mode sock features
	cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
	mode=editor
	case "${cmdline}" in
		*--gowl*) mode='gowl (THIS IS THE DESKTOP SESSION: tiny read-only evals only)' ;;
		*--lrg*)  mode='lrg display backend' ;;
		*--daemon*|*--fg-daemon*) mode=daemon ;;
	esac
	sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/cmacs-mcp-${pid}.sock"
	[[ -S "${sock}" ]] || sock='(none)'

	printf 'pid:      %s\n' "${pid}"
	printf 'mode:     %s\n' "${mode}"
	printf 'cmdline:  %s\n' "${cmdline:-?}"
	printf 'mcp:      %s\n' "${sock}"
	if [[ "${do_eval}" == 1 ]]
	then
		features="$(timeout 5 "${ctl}" --instance="${pid}" -o raw eval \
			'(and (fboundp (quote cmacs-compiled-features)) (cmacs-compiled-features))' \
			2>/dev/null || printf '(eval failed)')"
		printf 'features: %s\n' "${features}"
	fi
	printf '\n'
}

main () {
	local do_eval=1 ctl='' pid
	local -a pids=()

	while [[ $# -gt 0 ]]
	do
		case "${1}" in
			-h|--help) usage; exit 0 ;;
			--license)
				echo 'cmacs-probe.sh -- AGPL-3.0-or-later, see <https://www.gnu.org/licenses/>.'
				exit 0 ;;
			--no-eval) do_eval=0 ;;
			--emacsctl)
				[[ $# -ge 2 ]] || { usage >&2; exit 2; }
				ctl="${2}"
				shift ;;
			*) usage >&2; exit 2 ;;
		esac
		shift
	done

	if [[ -z "${ctl}" ]] && ! ctl="$(find_emacsctl)"
	then
		echo 'emacsctl not found (build cmacs, or pass --emacsctl PATH)' >&2
		exit 1
	fi

	# The first column of `emacsctl instances' is the pid.
	mapfile -t pids < <(timeout 5 "${ctl}" instances 2>/dev/null \
		| awk 'NR > 1 && $1 ~ /^[0-9]+$/ {print $1}')
	if [[ ${#pids[@]} -eq 0 ]]
	then
		echo 'No running cmacs instance answered on D-Bus.'
		for sock in "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"/cmacs-mcp-*.sock
		do
			printf 'stale or bus-less MCP socket: %s\n' "${sock}"
		done
		exit 0
	fi

	printf 'emacsctl: %s\n\n' "${ctl}"
	for pid in "${pids[@]}"
	do
		describe_pid "${ctl}" "${pid}" "${do_eval}"
	done
}

main "$@"
