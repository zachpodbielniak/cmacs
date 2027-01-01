#!/usr/bin/env bash
# cmacs-isa-check.sh --- refuse shipped code that needs a newer CPU
#
# Copyright (C) 2026 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# cmacs ships as one container image (./build-container) that immutablue
# installs on every generation of x86_64 and on aarch64.  Code compiled
# for the BUILDER's CPU runs there until the first instruction that CPU
# had and this one lacks, and then SIGILLs -- under --gowl, the whole
# desktop with it.  That is how a bundled ggml built -march=native on an
# AVX-512 builder took down sessions on CPUs without AVX-512 (venture
# #274).  Nothing at build time notices: the build is green, the tests
# pass on the machine that built it.
#
# Two checks:
#
#   static  Disassemble every ELF named and refuse any instruction on
#           registers past the architecture's baseline -- %ymm/%zmm
#           (AVX, AVX2, AVX-512) on x86_64, SVE z-registers on aarch64
#           -- unless the file is a runtime-selected ggml CPU variant
#           (libggml-cpu-*.so: only ever loaded on a CPU that has what
#           it was built for), the function is on the allow list
#           below (it checks the CPU itself before running), it is in a
#           Rust module on the list after that one, or it is
#           one version of a GCC target_clones function, which the
#           compiler's own resolver picks by cpuid (libregnum's air
#           and liquid solvers).  That is read off the symbol table,
#           never off the name alone: see isa_scan_file.
#   --qemu  Run Emacs under qemu user emulation with old CPU models and
#           have it load the ggml CPU backend.  Catches what a grep
#           cannot: an instruction on baseline registers that is still
#           newer than the baseline (BMI2, FMA on %xmm, ...).
#
# Native-compiled Lisp (*.eln) is skipped: libgccjit compiles it with
# no -march, and there are thousands of files.

set -o errexit
set -o nounset
set -o pipefail
shopt -s extglob

# Functions that use registers past the baseline ON PURPOSE, because
# they are only called after the CPU was asked.  Adding a name here is a
# claim that its caller checks cpuid (or equivalent) first -- say where
# in the comment.
#   dot_row_f16c  cmacs/ai-brigade/cmacs-brigade-index.c: chosen through
#                 __builtin_cpu_supports ("f16c") / ("avx"), scalar
#                 fallback otherwise.
CMACS_ISA_ALLOW_FUNCTIONS=(
	dot_row_f16c
)

# The same claim for Rust crates, whose symbols are mangled (they start
# with _R) and carry a hash that changes with every compiler, so they are
# matched by module path instead of by name.  Each entry names ONE backend
# module, never a crate: anything else in the crate is held to the
# baseline.  They reach the image through the lattice program and its
# libmatrix-glib (vodozemac's end-to-end encryption).  Where each asks:
#   aes, chacha20, curve25519-dalek, poly1305, sha2
#                 cpufeatures::new! ("avx2" / "vaes" / "avx512f"), a
#                 token tested before each call; portable code otherwise.
#   memchr        std::is_x86_feature_detected! ("avx2") on first use.
#                 Its One, Two and Three searchers are made only after
#                 the same test (is_available), and their private
#                 *_raw_avx2 methods stay functions of their own with
#                 some compilers (Fedora 44's).
#   core_arch     the _mm256_* intrinsics themselves, when the compiler
#                 did not inline them into one of the above.
CMACS_ISA_ALLOW_RUST=(
	'3aes8backends11x86_vaes(256|512)'
	'8chacha208backends4avx2'
	'16curve25519_dalek7backend6vector'
	'8poly13057backend4avx2'
	'4sha26sha5128x86_avx2'
	'6memchr4arch6x86_646memchr[0-9]+[a-z0-9_]+_raw9find_avx2$'
	'6memchr4arch6x86_644avx26memchr[A-Za-z0-9_]*[35](One|Two|Three)[0-9]+(r?find|count)_raw_avx2$'
	'4core9core_arch3x864avx2'
)

# Files that may use anything: ggml's per-level CPU backends.  ggml
# scores each against the running CPU (from a separately compiled
# feature check) and loads only one that fits.
CMACS_ISA_ALLOW_FILES='libggml-cpu-*.so'

# qemu CPU models to start Emacs under, oldest first.  Nehalem is
# SSE4.2 and nothing newer; Haswell is AVX2 without AVX-512 (TCG
# emulates no AVX-512, so this is also "a machine without it").
CMACS_ISA_QEMU_X86=(Nehalem Haswell)
CMACS_ISA_QEMU_ARM=(cortex-a57)

usage () {
	cat <<'EOF'
Usage: cmacs-isa-check.sh [OPTION]... PATH...

Refuse instructions newer than the architecture baseline in the ELF
files under PATH (files or directories), so a cmacs image runs on every
CPU it is installed on.

Options:
  --qemu EMACS   also start EMACS under qemu user emulation with old CPU
                 models and load ggml's CPU backend (skipped, with a
                 note, when qemu is not installed)
  --arch ARCH    architecture to check for (default: uname -m)
  -h, --help     show this help
  --license      show the license

Examples:
  # the tree, as `just isa-check' runs it
  admin/cmacs-isa-check.sh src/emacs src/emacsctl cmacs/api \
      deps/whisper.cpp/build/bin
  # a staged container tree, as the Containerfile runs it
  admin/cmacs-isa-check.sh /build/stage/usr
  # and prove it starts on a pre-AVX CPU
  admin/cmacs-isa-check.sh --qemu src/emacs src/emacs

Exit status: 0 clean, 1 a violation or a failed qemu run, 2 usage,
including a PATH that does not exist or holds no ELF file.
EOF
}

license () {
	echo 'cmacs-isa-check.sh is part of cmacs.'
	echo 'License: GNU AGPL version 3 or later <https://www.gnu.org/licenses/agpl.html>'
	echo 'This is free software: you are free to change and redistribute it.'
	echo 'There is NO WARRANTY, to the extent permitted by law.'
}

# Print each ELF file under the arguments, one per line, skipping .eln.
isa_list_elf () {
	local path
	local f
	local magic

	for path in "$@"
	do
		if [[ ! -e ${path} ]]
		then
			echo "cmacs-isa-check: no such file: ${path}" >&2
			return 2
		fi
		while IFS= read -r -d '' f
		do
			[[ ${f} == *.eln ]] && continue
			magic="$(head -c 4 -- "${f}" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
			if [[ ${magic} == 7f454c46 ]]
			then
				printf '%s\n' "${f}"
			fi
		done < <(find -H "${path}" -type f -print0)
	done
}

# Report the functions of one ELF file that use registers matching the
# regexp in $2, minus the allow list.  Prints FILE<TAB>FUNC<TAB>COUNT.
#
# NAME.VERSION passes when the file also has NAME as an indirect
# function (nm type `i'), NAME.resolver and NAME.default: what GCC emits
# for __attribute__ ((target_clones (...))).  Only the resolver can hand
# VERSION out, after asking the CPU, and .default runs everywhere else --
# so .default and .resolver themselves are held to the baseline.
isa_scan_file () {
	if [[ $# -ne 2 ]]
	then
		# shellcheck disable=SC2016  # literal backticks
		echo '`isa_scan_file()` requires 2 positional arguments' >&2
		echo 'isa_scan_file <file> <register-regexp>' >&2
		exit 2
	fi

	local file="${1}"
	local regs="${2}"
	local allow
	local rust
	local symbols

	allow="$(printf '%s\n' "${CMACS_ISA_ALLOW_FUNCTIONS[@]}")"
	rust="$(IFS='|'; printf '%s' "${CMACS_ISA_ALLOW_RUST[*]}")"
	# A stripped file has no symbols, so nothing in it passes as a clone.
	symbols="$(nm -- "${file}" 2>/dev/null \
		| awk '$2 == "i" || $3 ~ /\.(default|resolver)$/ { print $2 ":" $3 }' \
		|| true)"
	objdump -d --no-show-raw-insn -- "${file}" 2>/dev/null \
	| awk -v FILE="${file}" -v REGS="${regs}" -v ALLOW="${allow}" \
		-v RUST="${rust}" \
		-v SYMS="${symbols}" '
		# Whether FN is a version that a target_clones resolver picks.
		function is_clone (name,    dot, root, version) {
			dot = index(name, ".")
			if (dot == 0)
				return 0
			root = substr(name, 1, dot - 1)
			version = substr(name, dot + 1)
			if (version == "default" || version == "resolver")
				return 0
			return (("i:" root) in sym) \
				&& (("t:" root ".default") in sym || ("T:" root ".default") in sym) \
				&& (("t:" root ".resolver") in sym || ("T:" root ".resolver") in sym \
				    || ("W:" root ".resolver") in sym)
		}
		BEGIN {
			n = split(ALLOW, a, "\n")
			for (i = 1; i <= n; i++)
				if (a[i] != "")
					ok[a[i]] = 1
			n = split(SYMS, a, "\n")
			for (i = 1; i <= n; i++)
				sym[a[i]] = 1
		}
		/^[0-9a-f]+ <.*>:$/ {
			fn = $2
			sub(/^</, "", fn)
			sub(/>:$/, "", fn)
			next
		}
		$0 ~ REGS {
			base = fn
			sub(/\.(constprop|isra|part|cold|lto_priv)\..*$/, "", base)
			sub(/\.(cold)$/, "", base)
			if (!(base in ok) && !is_clone(base) \
			    && !(base ~ /^_R/ && base ~ RUST))
				hits[fn]++
		}
		END {
			for (f in hits)
				printf "%s\t%s\t%d\n", FILE, f, hits[f]
		}'
}

# The static check over every ELF file under the arguments.
isa_static () {
	local arch="${1}"
	shift
	local regs
	local f
	local bad=0
	local count=0
	local report
	local files

	case "${arch}" in
		x86_64|amd64)
			regs='%[yz]mm[0-9]'
			;;
		aarch64|arm64)
			regs='[[:space:],{]z[0-9]+\.[bhsdq]'
			;;
		*)
			echo "cmacs-isa-check: no baseline known for ${arch}; nothing checked" >&2
			return 0
			;;
	esac

	if ! command -v objdump >/dev/null 2>&1
	then
		echo 'cmacs-isa-check: objdump (binutils) is required' >&2
		return 2
	fi

	# Listed first, not in a process substitution: its failure on a path
	# that does not exist went nowhere, and nothing checked is not clean.
	if ! files="$(isa_list_elf "$@")"
	then
		return 2
	fi
	if [[ -z ${files} ]]
	then
		echo "cmacs-isa-check: no ELF file under: $*" >&2
		return 2
	fi

	while IFS= read -r f
	do
		count=$((count + 1))
		# shellcheck disable=SC2053  # the right side is a glob on purpose
		if [[ ${f##*/} == ${CMACS_ISA_ALLOW_FILES} ]]
		then
			continue
		fi
		report="$(isa_scan_file "${f}" "${regs}")"
		if [[ -n ${report} ]]
		then
			bad=1
			printf '%s\n' "${report}" | sort -t$'\t' -k3,3nr \
			| awk -F'\t' '{ printf "  %s: %s (%d instructions)\n", $1, $2, $3 }'
		fi
	done <<<"${files}"

	if [[ ${bad} -ne 0 ]]
	then
		echo "cmacs-isa-check: FAILED: instructions past the ${arch} baseline in shipped code (above)." >&2
		echo '  Build that code without -march=native/-mavx*, select it at run time, or' >&2
		echo '  allow-list a function whose caller checks the CPU (admin/cmacs-isa-check.sh).' >&2
		return 1
	fi
	echo "cmacs-isa-check: ${count} ELF file(s) clean for the ${arch} baseline"
	return 0
}

# Start EMACS under qemu with each old CPU model and load ggml's CPU
# backend through cmacs-whisper; a SIGILL anywhere on that path fails.
isa_qemu () {
	local arch="${1}"
	local emacs="${2}"
	local qemu
	local -a cpus
	local cpu
	local out
	local rc

	case "${arch}" in
		x86_64|amd64)
			qemu='qemu-x86_64'
			cpus=("${CMACS_ISA_QEMU_X86[@]}")
			;;
		aarch64|arm64)
			qemu='qemu-aarch64'
			cpus=("${CMACS_ISA_QEMU_ARM[@]}")
			;;
		*)
			echo "cmacs-isa-check: no qemu models for ${arch}; qemu run skipped"
			return 0
			;;
	esac
	if ! command -v "${qemu}" >/dev/null 2>&1
	then
		echo "cmacs-isa-check: ${qemu} not installed; qemu run skipped"
		return 0
	fi

	for cpu in "${cpus[@]}"
	do
		# No pipe: the substitution's status is Emacs's own.
		set +o errexit
		out="$("${qemu}" -cpu "${cpu}" "${emacs}" -Q --batch --eval '
(progn
  (if (fboundp (quote cmacs-whisper-print-system-info))
      (cmacs-whisper-print-system-info)
    (message "cmacs-whisper not built in"))
  (kill-emacs 0))' 2>&1)"
		rc=$?
		set -o errexit
		# qemu warns once per CPUID query about features TCG lacks.
		out="$(grep -v 'TCG doesn.t support requested feature' <<<"${out}" || true)"
		printf '%s\n' "${out}" | sed "s/^/  [${cpu}] /"
		if [[ ${rc} -ne 0 ]] \
			|| ! grep -q 'CPU :\|cmacs-whisper not built in' <<<"${out}"
		then
			echo "cmacs-isa-check: FAILED: ${emacs} under ${qemu} -cpu ${cpu} (exit ${rc})" >&2
			return 1
		fi
	done
	echo "cmacs-isa-check: ${emacs} loads ggml under ${cpus[*]}"
	return 0
}

main () {
	local arch
	local qemu_emacs=""
	local -a paths=()

	arch="$(uname -m)"
	while [[ $# -gt 0 ]]
	do
		case "${1}" in
			-h|--help)
				usage
				return 0
				;;
			--license)
				license
				return 0
				;;
			--qemu)
				if [[ $# -lt 2 ]]
				then
					echo 'cmacs-isa-check: --qemu needs an Emacs binary' >&2
					return 2
				fi
				qemu_emacs="${2}"
				shift 2
				;;
			--arch)
				if [[ $# -lt 2 ]]
				then
					echo 'cmacs-isa-check: --arch needs a value' >&2
					return 2
				fi
				arch="${2}"
				shift 2
				;;
			--)
				shift
				paths+=("$@")
				break
				;;
			-*)
				echo "cmacs-isa-check: unknown option: ${1}" >&2
				usage >&2
				return 2
				;;
			*)
				paths+=("${1}")
				shift
				;;
		esac
	done

	if [[ ${#paths[@]} -eq 0 ]]
	then
		usage >&2
		return 2
	fi

	isa_static "${arch}" "${paths[@]}"
	if [[ -n ${qemu_emacs} ]]
	then
		isa_qemu "${arch}" "${qemu_emacs}"
	fi
	return 0
}

main "$@"
