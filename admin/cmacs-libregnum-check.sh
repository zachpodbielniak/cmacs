#!/usr/bin/env bash
# cmacs-libregnum-check.sh --- is the installed libregnum whole, and does it run?
#
# Copyright (C) 2027 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# cmacs is the one place that ships libregnum: its shared library, lrgldr,
# lrgeditor and the other programs.  Immutablue takes them from the cmacs
# image.  A program that is missing, or that wants a library nobody
# installed, would otherwise show up on somebody's desktop.
#
# The Containerfile runs this over the staged tree; it works on any prefix.

set -euo pipefail

PROGRAMS=(lrgldr lrgpack lrgmaterial lrghrtf lrgrelay lrgeditor lrgeditorctl)
DATA=(materials changes hrtf creatures routines vehicles firearms cartridges
      projectiles armour hair headwear editor/themes editor/shaders)

usage () {
	cat <<'EOF'
cmacs-libregnum-check.sh - check an installed or staged libregnum

Usage: cmacs-libregnum-check.sh [options] [USR]

  USR          the prefix to check, e.g. /build/stage/usr (default: /usr)

Checks that every program is there, finds all its shared libraries and
answers --help; that the library, its headers and its data are there; and
that there is one liblibregnum and not two.

Options:
  -h, --help   show this help
  --license    show the license

Examples:
  admin/cmacs-libregnum-check.sh /build/stage/usr
  make install DESTDIR=/tmp/stage && admin/cmacs-libregnum-check.sh /tmp/stage/usr/local

Exit codes: 0 all there, 1 something is missing or does not run, 2 usage
EOF
}

bad=0
complain () {
	echo "cmacs-libregnum-check: $*" >&2
	bad=1
}

case "${1:-}" in
	-h|--help) usage; exit 0 ;;
	--license)
		echo 'License: GNU AGPL version 3 or later <https://www.gnu.org/licenses/agpl.html>'
		exit 0
		;;
	-*) usage >&2; exit 2 ;;
esac

usr="${1:-/usr}"
if [[ ! -d "${usr}" ]]
then
	echo "cmacs-libregnum-check: no such directory: ${usr}" >&2
	exit 2
fi

# The libdir is read off the tree: lib64 on Fedora, a multiarch one on
# Debian and Ubuntu.
mapfile -t libs < <(find "${usr}" -name 'liblibregnum.so.0' -not -path '*/share/*')
if [[ "${#libs[@]}" -ne 1 ]]
then
	complain "expected one liblibregnum.so.0 under ${usr}, found ${#libs[@]}"
	exit 1
fi
libdir="$(dirname "${libs[0]}")"
# The private directory of a staged tree is not in ld.so's cache yet.
export LD_LIBRARY_PATH="${libdir}:${libdir}/cmacs${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

for program in "${PROGRAMS[@]}"
do
	path="${usr}/bin/${program}"
	if [[ ! -x "${path}" ]]
	then
		complain "${program} is missing"
		continue
	fi
	missing="$(ldd "${path}" | grep 'not found' || true)"
	if [[ -n "${missing}" ]]
	then
		complain "${program} misses libraries:"$'\n'"${missing}"
		continue
	fi
	if ! timeout 30 "${path}" --help >/dev/null 2>&1
	then
		complain "${program} --help fails"
	fi
done

for folder in "${DATA[@]}"
do
	if [[ ! -d "${usr}/share/libregnum/${folder}" ]]
	then
		complain "the data folder ${folder} is missing"
	fi
done

if [[ ! -f "${usr}/include/libregnum/libregnum.h" ]]
then
	complain 'libregnum.h is missing'
fi

if [[ "${bad}" -ne 0 ]]
then
	exit 1
fi
echo "cmacs-libregnum-check: ${#PROGRAMS[@]} programs run from ${usr}/bin with ${libs[0]}"
