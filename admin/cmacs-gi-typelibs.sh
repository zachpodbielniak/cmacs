#!/usr/bin/env bash
# cmacs-gi-typelibs.sh --- typelibs for the libraries inside the executable
#
# Copyright (C) 2026 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# libregnum and graylib are linked into Emacs whole, with their symbols
# exported, but the typelibs their builds make name a shared library
# (liblibregnum.so.0, libgraylib.so.0).  GObject Introspection opens the
# library a typelib names: usually it is not on the search path and every
# function "could not be located", and if it is, a second copy registers
# its GTypes over the ones in the program.
#
# A typelib that names none means "the running program", so compile the
# same .gir again without that attribute.  Used by src/Makefile.in.

set -euo pipefail

print_help ()
{
    cat <<'HELP'
cmacs-gi-typelibs.sh [-I DIR]... OUTDIR GIR...

Write each GIR to OUTDIR without its shared-library entry and compile it
to OUTDIR/NAME.typelib.  A typelib newer than its GIR is left alone; a GIR
that is not there is skipped with a notice (built without g-ir-scanner).

  -I DIR      where the GIRs of dependencies are
  -h, --help  this text
  --license   the license

Example:
  cmacs-gi-typelibs.sh -I deps/graylib/build/gir src/cmacs-typelibs \
      deps/graylib/build/gir/Graylib-1.gir
HELP
}

main ()
{
    local -a include=()
    local outdir gir name

    while [[ $# -gt 0 ]]
    do
        case "${1}" in
            -h|--help) print_help; return 0;;
            --license) echo 'AGPL-3.0-or-later'; return 0;;
            -I) include+=("--includedir=${2:?-I needs a directory}"); shift 2;;
            -*) echo "${0##*/}: unknown option ${1}" >&2; return 2;;
            *) break;;
        esac
    done
    if [[ $# -lt 2 ]]
    then
        print_help >&2
        return 2
    fi
    outdir="${1}"
    shift

    if ! command -v g-ir-compiler >/dev/null 2>&1
    then
        echo 'NOTICE: no g-ir-compiler; gi-call will not reach libregnum' >&2
        return 0
    fi

    mkdir -p -- "${outdir}"
    for gir in "$@"
    do
        name="${gir##*/}"
        name="${name%.gir}"
        if [[ ! -f "${gir}" ]]
        then
            echo "NOTICE: ${gir} was not built; no GI for ${name}" >&2
            continue
        fi
        if [[ "${outdir}/${name}.typelib" -nt "${gir}" \
              && "${outdir}/${name}.typelib" -nt "${BASH_SOURCE[0]}" ]]
        then
            continue
        fi
        sed 's/^\([[:space:]]*\)shared-library="[^"]*"/\1/' "${gir}" \
            > "${outdir}/${name}.gir"
        # Under another name until it is whole.
        g-ir-compiler "${include[@]}" -o "${outdir}/${name}.new" \
            "${outdir}/${name}.gir"
        mv -f -- "${outdir}/${name}.new" "${outdir}/${name}.typelib"
        echo "  TYPELIB  ${outdir}/${name}.typelib"
    done
}

main "$@"
