/*
 * cmacs-cpatch.h — runtime C hot-patching: public API
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Phase-1: subsystem skeleton, DEFUN swap helper available, full
 * trampoline detour deferred to Phase-3.  See plan file.
 */

#ifndef CMACS_CPATCH_H
#define CMACS_CPATCH_H

#include "lisp.h"

#ifdef HAVE_CMACS_CPATCH

/* The name of something patched to run code from the shared object that
   ADDR is in, or nil.  That object must stay loaded until then. */
extern Lisp_Object cmacs_cpatch_user_of (void *addr);

#endif /* HAVE_CMACS_CPATCH */
#endif /* CMACS_CPATCH_H */
