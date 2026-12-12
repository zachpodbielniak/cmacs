/* cmacs-gobject.h — GObject ↔ elisp type bridge
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Maps GObject's ref-counted type system to elisp via Lisp_User_Ptr.
 * Creating an elisp reference calls g_object_ref().
 * Emacs GC finalizer calls g_object_unref().
 */

#ifndef CMACS_GOBJECT_H
#define CMACS_GOBJECT_H

#include <config.h>

#ifdef HAVE_CMACS_GLIB

#include <glib-object.h>
#include "lisp.h"

/* Wrap a GObject as an elisp user-ptr.
 * Takes a reference (calls g_object_ref). */
extern Lisp_Object cmacs_gobject_wrap (GObject *obj);

/* Extract the GObject from an elisp user-ptr.
 * Returns NULL if the object is not a wrapped GObject. */
extern GObject *cmacs_gobject_unwrap (Lisp_Object obj);

/* Check if an elisp value is a wrapped GObject. */
extern bool cmacs_gobject_p (Lisp_Object obj);

/* Called by the GC finalizer of a wrapped GObject in place of
   g_object_unref when non-NULL; it must drop exactly one reference.
   The wrapper may hold the LAST reference, and the object's dispose
   and finalize then run on Emacs's thread inside GC -- for an object
   another thread reads (a gowl monitor, read by the compositor's
   dispatch thread through weak pointers) that has to happen under
   that thread's lock.  gowl sets it (cmacs-gowl.c).  */
extern void (*cmacs_gobject_release_hook) (GObject *obj);

/* ── Boxed type wrapper ─────────────────────────────────────────────── */

/* A boxed value carries its GType so GI can look up methods. */
typedef struct
{
  GType type;
  gpointer data;
} CmacsBoxedValue;

/* Wrap a boxed value as an elisp user-ptr.
 * Copies via g_boxed_copy(); finalizer calls g_boxed_free(). */
extern Lisp_Object cmacs_boxed_wrap (GType type, gpointer boxed);

/* Extract the CmacsBoxedValue from an elisp user-ptr.
 * Returns NULL if not a wrapped boxed value. */
extern CmacsBoxedValue *cmacs_boxed_unwrap (Lisp_Object obj);

/* Check if an elisp value is a wrapped boxed value. */
extern bool cmacs_boxed_p (Lisp_Object obj);

/* Convert a GValue to the Lisp value gobject-get would return for it:
 * booleans to t/nil, every integer and enum/flags type to a fixnum,
 * floats to a float, strings to a string, objects and boxed values to
 * wrapped user-ptrs, and anything else to its printed contents.  Shared
 * by property reads and signal-parameter marshalling so the two never
 * disagree about a type.  Never signals.  */
extern Lisp_Object cmacs_gvalue_to_lisp (const GValue *val);

#endif /* HAVE_CMACS_GLIB */
#endif /* CMACS_GOBJECT_H */
