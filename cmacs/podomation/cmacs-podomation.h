/* cmacs-podomation.h — Podomation automation engine integration
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Embeds podomation (GObject-native event-driven automation) into CMacs
 * so that Emacs becomes a programmable automation platform.
 */

#ifndef CMACS_PODOMATION_H
#define CMACS_PODOMATION_H

#include <config.h>

#ifdef HAVE_CMACS_PODOMATION

#include <gio/gio.h>

/* Accessor for the shared PodEngine — used by pod-cmacs-module and
   pod-gowl-module which are compiled into temacs. */
struct _PodEngine;
extern struct _PodEngine *cmacs_podomation_get_engine (void);

/* Accessor for the cmacs PodModule template: the handler side of every
   rule that names `cmacs' without declaring a pod of it. */
struct _PodModule;
extern struct _PodModule *cmacs_podomation_get_cmacs_module (void);

/* ── Handlers that need Lisp ──────────────────────────────────────────
 *
 * The engine calls a handler from one of two places Lisp must not run in:
 * a worker thread (its own way of applying a time limit to a handler that
 * brings no asynchronous one), or, on the main thread, a stack it made
 * for the event, so that a pipe can be parked half way.  The garbage
 * collector scans the main thread from where its stack begins to where it
 * is, and on a stack of somebody else's making that range is not a stack
 * at all: it crashed at the first collection inside a rule.
 *
 * A module whose handlers reach Lisp, or the compositor, therefore gives
 * both of these to the engine, and does its work in a CmacsPodFunc, which
 * runs from Emacs's own loop, on Emacs's own stack.  The pipe is parked
 * meanwhile. */
/* Handle EVENT_NAME with PARAMS; TRUE on success, *RESULT (transfer full,
   may be floating) the answer if there is one. */
typedef gboolean (*CmacsPodFunc) (const gchar *event_name, GVariant *params,
                                  GVariant **result);

/* The body of a `handle_event': run FUNC where Lisp may run, and wait. */
extern gboolean cmacs_podomation_handle (CmacsPodFunc func,
                                         const gchar *event_name,
                                         GVariant *params, GVariant **result);

/* The body of a `handle_event_async'.  FUNC as above; NULL for a handler
   that needs neither, which then runs `handle_event' on a worker thread
   and holds nobody up. */
struct _PodEventHandler;
extern void cmacs_podomation_handle_async (struct _PodEventHandler *self,
                                           CmacsPodFunc func,
                                           const gchar *event_name,
                                           GVariant *event_data,
                                           GVariant *params,
                                           GCancellable *cancellable,
                                           GAsyncReadyCallback callback,
                                           gpointer user_data);

#endif /* HAVE_CMACS_PODOMATION */
#endif /* CMACS_PODOMATION_H */
