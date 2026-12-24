/* cmacs-gsurf-print.c --- print a gsurf page to PDF.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * gsurf prints (since 0.7), on every backend, so cmacs asks the view.
 * An earlier version drove WebKitPrintOperation itself, from the native
 * widget -- which a view under --lrg does not have -- and took "failed"
 * for the last word on the operation, when WebKit says "finished" after
 * it.  The result goes to an optional one-shot Lisp callback through the
 * cookie registry.  */

#include <config.h>

#ifdef HAVE_CMACS_GSURF

#include "lisp.h"
#include "cmacs-gsurf.h"
#include "cmacs-gsurf-internal.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-glib-loop.h"

typedef struct
{
  GsurfView *gv;        /* reffed for the async gap */
  uint64_t   cb_cookie; /* 0 = no callback */
  char      *path;      /* owned destination path */
  gboolean   ok;
} CmacsGsurfPrint;

static gboolean
print_main (gpointer data)
{
  CmacsGsurfPrint *c = data;

  if (c->cb_cookie)
    cmacs_dispatch_callback_invoke1 (c->cb_cookie,
                                     c->ok ? build_string (c->path) : Qnil);
  g_object_unref (c->gv);
  g_free (c->path);
  g_free (c);
  return G_SOURCE_REMOVE;
}

static void
print_done (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfPrint *c = user;
  g_autoptr (GError) err = NULL;

  (void) source;
  c->ok = gsurf_view_export_finish (c->gv, res, &err);
  if (!c->ok)
    g_warning ("gsurf: printing to %s: %s", c->path,
               err ? err->message : "failed");
  g_main_context_invoke (cmacs_glib_get_context (), print_main, c);
}

void
cmacs_gsurf_print_pdf (CmacsGsurfView *v, const char *path,
                       Lisp_Object callback)
{
  CmacsGsurfPrint *c = g_new0 (CmacsGsurfPrint, 1);

  c->gv        = g_object_ref (cmacs_gsurf_view_gsurf (v));
  c->path      = g_strdup (path);
  c->cb_cookie = NILP (callback) ? 0
    : cmacs_dispatch_callback_register (callback);
  gsurf_view_export_async (c->gv, GSURF_VIEW_EXPORT_PDF, c->path, NULL,
                           print_done, c);
}

#endif /* HAVE_CMACS_GSURF */
