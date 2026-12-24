/* cmacs-gsurf-snapshot.c --- page snapshots for the gsurf browser.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Renders a gsurf view to a PNG file.  We call webkit_web_view_get_snapshot
 * directly on the native widget (rather than gsurf's wrapper, which is fixed
 * to the visible region) so the caller can request the full document.  The
 * result is delivered to an optional one-shot Lisp callback via the
 * staticpro'd cookie registry, hopping onto the cmacs main context first
 * (the whisper/JS pattern; never hold a raw Lisp_Object across the gap).
 *
 * A view under --lrg has no native widget; there gsurf's wrapper does it,
 * and the visible region is all there is. */

#include <config.h>

#ifdef HAVE_CMACS_GSURF

#include "lisp.h"
#include "cmacs-gsurf.h"
#include "cmacs-gsurf-internal.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-glib-loop.h"

#include <cairo.h>
#include <webkit2/webkit2.h>

typedef struct
{
  WebKitWebView *view;     /* reffed; NULL without a native widget */
  GsurfView     *gv;       /* reffed */
  uint64_t       cb_cookie;/* 0 = no callback */
  char          *path;     /* owned destination path */
  gboolean       ok;
} CmacsGsurfSnap;

static gboolean
snap_main (gpointer data)
{
  CmacsGsurfSnap *c = data;
  if (c->cb_cookie)
    cmacs_dispatch_callback_invoke1 (c->cb_cookie,
                                     c->ok ? build_string (c->path) : Qnil);
  g_free (c->path);
  g_clear_object (&c->view);
  g_object_unref (c->gv);
  g_free (c);
  return G_SOURCE_REMOVE;
}

static void
snap_finish (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfSnap *c = user;
  GError *err = NULL;
  (void) source;
  cairo_surface_t *surf =
    webkit_web_view_get_snapshot_finish (c->view, res, &err);
  if (surf != NULL)
    {
      c->ok = (cairo_surface_write_to_png (surf, c->path)
               == CAIRO_STATUS_SUCCESS);
      cairo_surface_destroy (surf);
    }
  g_clear_error (&err);
  g_main_context_invoke (cmacs_glib_get_context (), snap_main, c);
}

/* The same for a view without a native widget: gsurf answers in PNG. */
static void
snap_finish_png (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfSnap *c = user;
  g_autoptr (GError) err = NULL;
  g_autoptr (GBytes) png = gsurf_view_get_snapshot_finish (c->gv, res, &err);

  (void) source;
  if (png != NULL && g_bytes_get_size (png) > 0)
    {
      gsize len;
      const gchar *data = g_bytes_get_data (png, &len);

      c->ok = g_file_set_contents (c->path, data, (gssize) len, NULL);
    }
  g_main_context_invoke (cmacs_glib_get_context (), snap_main, c);
}

void
cmacs_gsurf_snapshot (CmacsGsurfView *v, const char *path,
                      Lisp_Object callback, bool full_page)
{
  void *w = cmacs_gsurf_view_native_widget (v);
  if (w == NULL && full_page)
    xsignal1 (intern ("cmacs-gsurf-error"),
              build_string ("a snapshot of the whole page is not possible "
                            "under --lrg; print it to PDF instead"));
  CmacsGsurfSnap *c = g_new0 (CmacsGsurfSnap, 1);
  c->gv        = g_object_ref (cmacs_gsurf_view_gsurf (v));
  c->view      = w != NULL ? g_object_ref (WEBKIT_WEB_VIEW (w)) : NULL;
  c->path      = g_strdup (path);
  c->cb_cookie = NILP (callback) ? 0
    : cmacs_dispatch_callback_register (callback);
  if (w == NULL)
    {
      gsurf_view_get_snapshot_async (c->gv, NULL, snap_finish_png, c);
      return;
    }
  webkit_web_view_get_snapshot (
    WEBKIT_WEB_VIEW (w),
    full_page ? WEBKIT_SNAPSHOT_REGION_FULL_DOCUMENT
              : WEBKIT_SNAPSHOT_REGION_VISIBLE,
    WEBKIT_SNAPSHOT_OPTIONS_NONE, NULL, snap_finish, c);
}

#endif /* HAVE_CMACS_GSURF */
