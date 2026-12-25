/* cmacs-gnuseye-defuns.c --- Elisp <-> globe boundary DEFUNs.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * The Lisp-facing core of GNU's Eye.  Owns the per-buffer layer store
 * (a hash of layer-id -> normalised entity vector), turns entities into
 * globe markers via the plain-C render half (cmacs-gnuseye-globe.h), and
 * stashes each entity's plist as the marker node's libregnum payload so a
 * pick returns the full record.  Never includes <libregnum.h> -- it talks
 * to the render half through the opaque CmacsLibregnumRenderCtx. */

#include <config.h>

#ifdef HAVE_CMACS_GNUSEYE

#include "lisp.h"
#include "buffer.h"
#include "coding.h"
#include "systime.h"
#include "cmacs-gnuseye.h"
#include "cmacs-gnuseye-globe.h"
#include "cmacs-gnuseye-geomath.h"
#include "cmacs-libregnum.h"
#include "cmacs-libregnum-render.h"
#include "cmacs-glib-loop.h"
#include "window.h"

/* Cached keyword symbols for the normalised entity plist (set in syms_of). */
static Lisp_Object QCge_id, QCge_lat, QCge_lon, QCge_alt, QCge_heading,
  QCge_scale, QCge_kind, QCge_color, QCge_label, QCge_label_mode, QCge_trail,
  QCge_polygon, QCge_texture;

/* buffer -> (hash layer-id -> entity-vector).  GC-rooted via staticpro. */
static Lisp_Object Vcmacs_gnuseye__layers;

static void
ensure_layers_table (void)
{
  if (NILP (Vcmacs_gnuseye__layers))
    Vcmacs_gnuseye__layers = CALLN (Fmake_hash_table, QCtest, Qeq);
}

/* Inner per-buffer layer hash, creating it on demand when CREATE. */
static Lisp_Object
buffer_layers (Lisp_Object buffer, bool create)
{
  ensure_layers_table ();
  Lisp_Object inner = Fgethash (buffer, Vcmacs_gnuseye__layers, Qnil);
  if (NILP (inner) && create)
    {
      inner = CALLN (Fmake_hash_table, QCtest, Qeq);
      Fputhash (buffer, inner, Vcmacs_gnuseye__layers);
    }
  return inner;
}

/* ── plist readers ─────────────────────────────────────────────────── */

static double
ge_double (Lisp_Object plist, Lisp_Object key, double def)
{
  Lisp_Object v = plist_get (plist, key);
  if (NILP (v)) return def;
  if (FIXNUMP (v)) return (double) XFIXNUM (v);
  if (FLOATP (v)) return XFLOAT_DATA (v);
  return def;
}

static int
ge_int (Lisp_Object plist, Lisp_Object key, int def)
{
  Lisp_Object v = plist_get (plist, key);
  if (FIXNUMP (v)) return (int) XFIXNUM (v);
  return def;
}

/* Encoded-UTF-8 string field, or NULL.  Stores the encoded Lisp string in
 * *KEEP so its bytes stay live for the duration of the caller's use. */
static const char *
ge_string (Lisp_Object plist, Lisp_Object key, Lisp_Object *keep)
{
  Lisp_Object v = plist_get (plist, key);
  if (!STRINGP (v)) return NULL;
  *keep = ENCODE_UTF_8 (v);
  return SSDATA (*keep);
}

/* V as a double.  Feeds leave holes in their data; 0 stands in for one. */
static double
ge_number (Lisp_Object v)
{
  return NUMBERP (v) ? XFLOATINT (v) : 0.0;
}

/* ── Frames ──────────────────────────────────────────────────────────
 * The globe is drawn when something changed, not on a clock.  Whatever
 * changed asks through eye_redraw, which draws once when control is back
 * in the main loop, however many layers a tick pushed.  The markers are
 * rebuilt by the render context's prepare hook, so once per frame too --
 * and not at all while nobody is looking. */

/* Sets of view ids (GUINT_TO_POINTER): the globes there are, those that
 * want a frame, and those whose layers changed since their markers were
 * built.  Ids are never reused; one whose view is gone finds nothing. */
static GHashTable *s_globes, *s_want, *s_stale;

static void rebuild_markers (CmacsLibregnumView *v);

static gpointer
eye_key (CmacsLibregnumView *v)
{
  return GUINT_TO_POINTER (cmacs_libregnum_view_get_id (v));
}

static gboolean
eye_frame (gpointer unused)
{
  GHashTableIter it;
  gpointer id;

  (void) unused;
  g_hash_table_iter_init (&it, s_want);
  while (g_hash_table_iter_next (&it, &id, NULL))
    {
      CmacsLibregnumView *v =
        cmacs_libregnum_view_lookup (GPOINTER_TO_UINT (id));
      g_hash_table_iter_remove (&it);
      /* A globe nobody sees waits: showing its window asks again. */
      if (v && !NILP (Fget_buffer_window (cmacs_libregnum_view_get_buffer (v),
                                          make_fixnum (0))))
        cmacs_libregnum_view_request_redraw (v);
    }
  return G_SOURCE_REMOVE;
}

static void
eye_redraw (CmacsLibregnumView *v)
{
  GSource *src;

  if (!v || !s_want) return;
  if (!g_hash_table_add (s_want, eye_key (v))
      || g_hash_table_size (s_want) > 1)
    return;                             /* one is on its way */
  src = g_idle_source_new ();
  g_source_set_priority (src, G_PRIORITY_DEFAULT);
  g_source_set_callback (src, eye_frame, NULL, NULL);
  g_source_attach (src, cmacs_glib_get_context ());
  g_source_unref (src);
}

/* The render context of view DATA is about to be drawn, or asked about
 * its markers. */
static void
eye_prepare (gpointer data)
{
  CmacsLibregnumView *v =
    cmacs_libregnum_view_lookup (GPOINTER_TO_UINT (data));

  if (v && g_hash_table_remove (s_stale, data))
    rebuild_markers (v);
}

/* The render half got a new texture for the globe in R. */
static void
eye_redraw_ctx (CmacsLibregnumRenderCtx *r)
{
  GHashTableIter it;
  gpointer id;

  g_hash_table_iter_init (&it, s_globes);
  while (g_hash_table_iter_next (&it, &id, NULL))
    {
      CmacsLibregnumView *v =
        cmacs_libregnum_view_lookup (GPOINTER_TO_UINT (id));
      if (!v)
        g_hash_table_iter_remove (&it);
      else if (cmacs_libregnum_view_get_render_ctx (v) == r)
        eye_redraw (v);
    }
}

/* V holds a globe: hook its frames up. */
static void
eye_register (CmacsLibregnumView *v)
{
  if (!s_globes)
    {
      s_globes = g_hash_table_new (NULL, NULL);
      s_want = g_hash_table_new (NULL, NULL);
      s_stale = g_hash_table_new (NULL, NULL);
      cmacs_gnuseye_set_redraw_func (eye_redraw_ctx);
    }
  g_hash_table_add (s_globes, eye_key (v));
  cmacs_libregnum_render_ctx_set_prepare_hook
    (cmacs_libregnum_view_get_render_ctx (v), eye_prepare, eye_key (v), NULL);
}

/* V's layers changed. */
static void
eye_mark_stale (CmacsLibregnumView *v)
{
  if (!v || !s_stale) return;
  g_hash_table_add (s_stale, eye_key (v));
  eye_redraw (v);
}

/* ── Flights ─────────────────────────────────────────────────────────
 * A great-circle flight of the camera, on its own timer: the distance
 * eases between the two ends with a hop in the middle on long ones, so
 * the globe never fills the screen on the way.  Touching the globe ends
 * it (the camera is no longer where the last step put it). */

#define FLIGHT_MS 16

static struct
{
  GSource *source;
  guint    view;
  gint64   start_us;
  double   secs, hop;
  double   from[7], to[7], last[7];     /* position, target, fov */
} s_flight;

static void
flight_camera (CmacsLibregnumRenderCtx *r, double c[7])
{
  cmacs_libregnum_render_ctx_get_camera_state (r, &c[0], &c[1], &c[2],
                                               &c[3], &c[4], &c[5], &c[6]);
}

static void
flight_place (CmacsLibregnumRenderCtx *r, const double c[7])
{
  cmacs_libregnum_render_ctx_set_camera_state (r, c[0], c[1], c[2],
                                               c[3], c[4], c[5], c[6]);
}

static void
flight_end (void)
{
  if (!s_flight.source) return;
  g_source_destroy (s_flight.source);
  g_source_unref (s_flight.source);
  s_flight.source = NULL;
}

/* Where the camera is at K (0..1) of the way from A to B. */
static void
flight_at (const double a[7], const double b[7], double hop, double k,
           bool flat, double out[7])
{
  double la = sqrt (a[0]*a[0] + a[1]*a[1] + a[2]*a[2]);
  double lb = sqrt (b[0]*b[0] + b[1]*b[1] + b[2]*b[2]);
  double dot, ang, wa = 1.0 - k, wb = k, len = 0.0, dist;
  int i;

  for (i = 0; i < 7; i++) out[i] = a[i] + (b[i] - a[i]) * k;
  if (flat || la < 1e-6 || lb < 1e-6) return;
  dot = (a[0]*b[0] + a[1]*b[1] + a[2]*b[2]) / (la * lb);
  ang = acos (CLAMP (dot, -1.0, 1.0));
  /* At opposite ends of the Earth every way is as good: any will do, and
     the straight weights below find one except exactly there. */
  if (ang > 1e-4 && ang < M_PI - 1e-3)
    {
      wa = sin ((1.0 - k) * ang) / sin (ang);
      wb = sin (k * ang) / sin (ang);
    }
  for (i = 0; i < 3; i++)
    {
      out[i] = a[i] / la * wa + b[i] / lb * wb;
      len += out[i] * out[i];
    }
  len = sqrt (len);
  dist = exp (log (la) * (1.0 - k) + log (lb) * k) + hop * sin (M_PI * k);
  for (i = 0; i < 3; i++)
    out[i] = len > 1e-6 ? out[i] / len * dist : b[i];
}

static gboolean
flight_step (gpointer unused)
{
  CmacsLibregnumView *v = cmacs_libregnum_view_lookup (s_flight.view);
  CmacsLibregnumRenderCtx *r;
  double now[7], k;
  int i;

  (void) unused;
  if (!v)
    {
      flight_end ();
      return G_SOURCE_REMOVE;
    }
  r = cmacs_libregnum_view_get_render_ctx (v);
  flight_camera (r, now);
  for (i = 0; i < 6; i++)
    if (fabs (now[i] - s_flight.last[i]) > 1e-3)
      {
        flight_end ();                  /* someone else has the camera */
        return G_SOURCE_REMOVE;
      }
  k = (double) (g_get_monotonic_time () - s_flight.start_us) / 1e6
      / s_flight.secs;
  if (k >= 1.0)
    {
      flight_place (r, s_flight.to);
      flight_end ();
      eye_redraw (v);
      return G_SOURCE_REMOVE;
    }
  k = k * k * (3.0 - 2.0 * k);
  flight_at (s_flight.from, s_flight.to, s_flight.hop, k,
             cmacs_gnuseye_flat_p (r), now);
  flight_place (r, now);
  flight_camera (r, s_flight.last);     /* as stored: floats */
  eye_redraw (v);
  return G_SOURCE_CONTINUE;
}

/* V's camera stands at the goal: put it back to FROM and fly there. */
static void
flight_start (CmacsLibregnumView *v, const double from[7])
{
  CmacsLibregnumRenderCtx *r = cmacs_libregnum_view_get_render_ctx (v);
  double la, lb, ang;

  flight_end ();
  memcpy (s_flight.from, from, sizeof s_flight.from);
  flight_camera (r, s_flight.to);
  la = sqrt (from[0]*from[0] + from[1]*from[1] + from[2]*from[2]);
  lb = sqrt (s_flight.to[0]*s_flight.to[0] + s_flight.to[1]*s_flight.to[1]
             + s_flight.to[2]*s_flight.to[2]);
  if (la < 1e-6 || lb < 1e-6) return;
  ang = (from[0]*s_flight.to[0] + from[1]*s_flight.to[1]
         + from[2]*s_flight.to[2]) / (la * lb);
  ang = acos (CLAMP (ang, -1.0, 1.0));
  if (ang < 1e-3 && fabs (la - lb) < 1e-2) return;
  s_flight.secs = 0.55 + 0.7 * ang / M_PI;
  s_flight.hop = 3.5 * ang / M_PI;
  s_flight.view = cmacs_libregnum_view_get_id (v);
  s_flight.start_us = g_get_monotonic_time ();
  flight_place (r, from);
  flight_camera (r, s_flight.last);
  s_flight.source = g_timeout_source_new (FLIGHT_MS);
  g_source_set_callback (s_flight.source, flight_step, NULL, NULL);
  g_source_attach (s_flight.source, cmacs_glib_get_context ());
}

/* Render one entity plist onto CTX/V; returns the marker node id or -1. */
static int
render_entity (CmacsLibregnumView *v, CmacsLibregnumRenderCtx *ctx,
               Lisp_Object e)
{
  if (!CONSP (e)) return -1;
  double lat = ge_double (e, QCge_lat, 0.0);
  double lon = ge_double (e, QCge_lon, 0.0);
  double alt = ge_double (e, QCge_alt, 0.0);
  double hdg = ge_double (e, QCge_heading, -1.0);
  double scl = ge_double (e, QCge_scale, 1.0);
  int kind = ge_int (e, QCge_kind, CMACS_GNUSEYE_MARKER_GENERIC);
  unsigned int rgba = (unsigned int) ge_int (e, QCge_color, 0xffd24aff);
  int lmode = ge_int (e, QCge_label_mode, 1 /* selected */);
  Lisp_Object keep_id = Qnil, keep_label = Qnil;
  const char *id = ge_string (e, QCge_id, &keep_id);
  const char *label = ge_string (e, QCge_label, &keep_label);

  /* Optional :texture -- a textured sphere (real planet map) at the
   * entity's exact scale; the flat marker shrinks well inside it (it stays
   * the pick target + the keyless fallback when the map file is absent). */
  Lisp_Object keep_tex = Qnil;
  const char *tex = ge_string (e, QCge_texture, &keep_tex);
  gboolean textured = (tex && *tex && id && *id)
    && cmacs_gnuseye_set_body (ctx, id, lat, lon, alt, 0.099 * scl, rgba, tex);

  int nid = cmacs_gnuseye_add_marker (ctx, kind, lat, lon, alt, hdg,
                                      textured ? scl * 0.80 : scl,
                                      rgba, id, label, lmode);
  if (nid >= 0)
    cmacs_libregnum_view_set_payload (v, (guint) nid, e);

  /* Optional trail: a vector/list of [lat lon alt] samples -> arc. */
  Lisp_Object trail = plist_get (e, QCge_trail);
  if (VECTORP (trail) && ASIZE (trail) >= 2)
    {
      ptrdiff_t n = ASIZE (trail);
      double *la = xmalloc (sizeof (double) * n);
      double *lo = xmalloc (sizeof (double) * n);
      double *al = xmalloc (sizeof (double) * n);
      for (ptrdiff_t i = 0; i < n; i++)
        {
          Lisp_Object p = AREF (trail, i);
          double a = 0, b = 0, c = 0;
          if (VECTORP (p) && ASIZE (p) >= 2)
            {
              a = ge_number (AREF (p, 0));
              b = ge_number (AREF (p, 1));
              c = ASIZE (p) >= 3 ? ge_number (AREF (p, 2)) : 0.0;
            }
          else if (CONSP (p))
            {
              a = ge_number (XCAR (p));
              Lisp_Object r = XCDR (p);
              if (CONSP (r)) { b = ge_number (XCAR (r)); r = XCDR (r); }
              if (CONSP (r)) c = ge_number (XCAR (r));
            }
          la[i] = a; lo[i] = b; al[i] = c;
        }
      cmacs_gnuseye_add_arc (ctx, la, lo, al, (int) n, rgba & 0xffffffb0);
      xfree (la); xfree (lo); xfree (al);
    }

  /* Optional polygon: a vector/list of [lat lon] vertices -> a translucent
   * filled region draped on the globe (weather alert zones, AOIs).  Drawn
   * per-tick (cleared with the markers).  The entity's :color carries the
   * fill colour + alpha (use "#rrggbbaa" for a see-through wash). */
  Lisp_Object poly = plist_get (e, QCge_polygon);
  if (VECTORP (poly) && ASIZE (poly) >= 3)
    {
      ptrdiff_t n = ASIZE (poly);
      double *la = xmalloc (sizeof (double) * n);
      double *lo = xmalloc (sizeof (double) * n);
      for (ptrdiff_t i = 0; i < n; i++)
        {
          Lisp_Object p = AREF (poly, i);
          double a = 0, b = 0;
          if (VECTORP (p) && ASIZE (p) >= 2)
            { a = ge_number (AREF (p, 0)); b = ge_number (AREF (p, 1)); }
          else if (CONSP (p))
            {
              a = ge_number (XCAR (p));
              if (CONSP (XCDR (p))) b = ge_number (XCAR (XCDR (p)));
            }
          la[i] = a; lo[i] = b;
        }
      /* Force a translucent wash for the fill regardless of the entity's
       * (opaque) marker colour, so a zone overlay stays see-through. */
      cmacs_gnuseye_add_polygon (ctx, la, lo, (int) n,
                                 (rgba & 0xffffff00u) | 0x66u, FALSE);
      xfree (la); xfree (lo);
    }
  return nid;
}

/* Rebuild V's whole marker set from every registered layer.  The
 * persistent globe (background sphere) survives; only markers/arcs are
 * cleared and re-added.  Runs from inside a frame: no Lisp is called. */
static void
rebuild_markers (CmacsLibregnumView *v)
{
  Lisp_Object buffer = cmacs_libregnum_view_get_buffer (v);
  CmacsLibregnumRenderCtx *ctx = cmacs_libregnum_view_get_render_ctx (v);
  if (!ctx) return;

  cmacs_gnuseye_clear_markers (ctx);

  Lisp_Object inner = buffer_layers (buffer, false);
  if (HASH_TABLE_P (inner))
    {
      struct Lisp_Hash_Table *h = XHASH_TABLE (inner);
      DOHASH (h, k, val)
        {
          (void) k;
          if (!VECTORP (val)) continue;
          ptrdiff_t n = ASIZE (val);
          for (ptrdiff_t i = 0; i < n; i++)
            render_entity (v, ctx, AREF (val, i));
        }
    }
}

/* ── DEFUNs ─────────────────────────────────────────────────────────── */

DEFUN ("cmacs-gnuseye-supported-p", Fcmacs_gnuseye_supported_p,
       Scmacs_gnuseye_supported_p, 0, 0, 0,
       doc: /* Return t when cmacs-gnuseye (GNU's Eye) is built into this cmacs.  */)
  (void)
{
  return Qt;
}

DEFUN ("cmacs-gnuseye-attach", Fcmacs_gnuseye_attach,
       Scmacs_gnuseye_attach, 1, 4, 0,
       doc: /* Attach a GNU's Eye globe view to BUFFER.
WIDTH and HEIGHT default to 900x600.  BASE-TEXTURE is the path of an
equirectangular Earth image (nil uses a built-in fallback); it is decoded
in the background and swapped in when it is ready.  Builds the persistent
globe.  Frames are drawn when something changes, not on a clock.
Idempotent.  */)
  (Lisp_Object buffer, Lisp_Object width, Lisp_Object height,
   Lisp_Object base_texture)
{
  CHECK_BUFFER (buffer);
  int w = NILP (width)  ? 900 : (CHECK_FIXNAT (width),  XFIXNUM (width));
  int h = NILP (height) ? 600 : (CHECK_FIXNAT (height), XFIXNUM (height));

  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v)
    v = cmacs_libregnum_view_new (buffer, w, h);
  if (!v)
    xsignal1 (Qcmacs_gnuseye_error, build_string ("could not create view"));

  CmacsLibregnumRenderCtx *ctx = cmacs_libregnum_view_get_render_ctx (v);
  const char *tex = NULL;
  Lisp_Object keep = Qnil;
  if (STRINGP (base_texture))
    {
      keep = ENCODE_FILE (base_texture);
      tex = SSDATA (keep);
    }
  if (!cmacs_gnuseye_build (ctx, tex))
    xsignal1 (Qcmacs_gnuseye_error, build_string ("globe build failed"));

  eye_register (v);
  eye_mark_stale (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-detach", Fcmacs_gnuseye_detach,
       Scmacs_gnuseye_detach, 1, 1, 0,
       doc: /* Detach and destroy the GNU's Eye view bound to BUFFER.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  if (!NILP (Vcmacs_gnuseye__layers))
    Fremhash (buffer, Vcmacs_gnuseye__layers);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (v) cmacs_libregnum_view_destroy (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-attached-p", Fcmacs_gnuseye_attached_p,
       Scmacs_gnuseye_attached_p, 1, 1, 0,
       doc: /* Return t if BUFFER has an attached GNU's Eye globe view.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  return cmacs_libregnum_view_for_buffer (buffer) ? Qt : Qnil;
}

DEFUN ("cmacs-gnuseye-set-entities", Fcmacs_gnuseye_set_entities,
       Scmacs_gnuseye_set_entities, 3, 3, 0,
       doc: /* Set LAYER-ID's ENTITIES on BUFFER's globe and rebuild markers.
LAYER-ID is a symbol identifying the data layer.  ENTITIES is a vector of
normalised entity plists with keys :id :lat :lon :alt :heading :scale
:kind (integer) :color (integer 0xRRGGBBAA) :label :label-mode :trail,
plus any extra keys (e.g. :detail :data) preserved as the marker's pick
payload.  Replaces this layer's entities; other layers are unaffected.  */)
  (Lisp_Object buffer, Lisp_Object layer_id, Lisp_Object entities)
{
  CHECK_BUFFER (buffer);
  CHECK_SYMBOL (layer_id);
  if (!VECTORP (entities))
    xsignal1 (Qcmacs_gnuseye_error,
              build_string ("ENTITIES must be a vector"));
  if (!cmacs_libregnum_view_for_buffer (buffer))
    xsignal1 (Qcmacs_gnuseye_error,
              build_string ("no GNU's Eye view attached to buffer"));
  Lisp_Object inner = buffer_layers (buffer, true);
  Fputhash (layer_id, entities, inner);
  eye_mark_stale (cmacs_libregnum_view_for_buffer (buffer));
  return Qt;
}

DEFUN ("cmacs-gnuseye-clear-layer", Fcmacs_gnuseye_clear_layer,
       Scmacs_gnuseye_clear_layer, 2, 2, 0,
       doc: /* Remove LAYER-ID's entities from BUFFER's globe and rebuild.  */)
  (Lisp_Object buffer, Lisp_Object layer_id)
{
  CHECK_BUFFER (buffer);
  CHECK_SYMBOL (layer_id);
  Lisp_Object inner = buffer_layers (buffer, false);
  if (HASH_TABLE_P (inner))
    {
      Fremhash (layer_id, inner);
      eye_mark_stale (cmacs_libregnum_view_for_buffer (buffer));
    }
  return Qt;
}

DEFUN ("cmacs-gnuseye-entity-at", Fcmacs_gnuseye_entity_at,
       Scmacs_gnuseye_entity_at, 2, 2, 0,
       doc: /* Return the entity plist for marker NODE-ID in BUFFER, or nil.  */)
  (Lisp_Object buffer, Lisp_Object node_id)
{
  CHECK_BUFFER (buffer);
  CHECK_FIXNAT (node_id);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  eye_prepare (eye_key (v));
  /* Payloads outlive the markers of an earlier, larger set. */
  if (XFIXNUM (node_id) >= cmacs_libregnum_render_ctx_node_count
                             (cmacs_libregnum_view_get_render_ctx (v)))
    return Qnil;
  return cmacs_libregnum_view_get_payload (v, (guint) XFIXNUM (node_id));
}

DEFUN ("cmacs-gnuseye-fly-to", Fcmacs_gnuseye_fly_to,
       Scmacs_gnuseye_fly_to, 3, 5, 0,
       doc: /* Point BUFFER's globe camera at LAT, LON.
RANGE is the camera distance in world units (default 18).  When ANIMATE
is non-nil, fly there -- about a second, along a great circle, until the
user takes hold of the globe; otherwise be there at once.  */)
  (Lisp_Object buffer, Lisp_Object lat, Lisp_Object lon, Lisp_Object range,
   Lisp_Object animate)
{
  if (!NILP (range))
    CHECK_NUMBER (range);
  CHECK_NUMBER (lat);
  CHECK_NUMBER (lon);

  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  CmacsLibregnumRenderCtx *ctx = cmacs_libregnum_view_get_render_ctx (v);
  double rng = NILP (range) ? 18.0 : XFLOATINT (range);
  double from[7];
  flight_end ();
  flight_camera (ctx, from);
  cmacs_gnuseye_camera_goto (ctx, XFLOATINT (lat), XFLOATINT (lon), rng);
  if (!NILP (animate))
    flight_start (v, from);
  eye_redraw (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-set-spin", Fcmacs_gnuseye_set_spin,
       Scmacs_gnuseye_set_spin, 2, 2, 0,
       doc: /* Set BUFFER's globe spin to DEG degrees about the polar axis.  */)
  (Lisp_Object buffer, Lisp_Object deg)
{
  CHECK_NUMBER (deg);

  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  cmacs_gnuseye_globe_set_spin (cmacs_libregnum_view_get_render_ctx (v),
                                XFLOATINT (deg));
  eye_redraw (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-redraw", Fcmacs_gnuseye_redraw,
       Scmacs_gnuseye_redraw, 1, 1, 0,
       doc: /* Request a redraw of BUFFER's globe view.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (v) eye_redraw (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-snapshot", Fcmacs_gnuseye_snapshot,
       Scmacs_gnuseye_snapshot, 2, 2, 0,
       doc: /* Render BUFFER's globe to PATH as a PNG (headless-safe).
Returns t on success or signals `cmacs-gnuseye-error' with the reason.  */)
  (Lisp_Object buffer, Lisp_Object path)
{
  CHECK_BUFFER (buffer);
  CHECK_STRING (path);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v)
    xsignal1 (Qcmacs_gnuseye_error, build_string ("no view attached"));
  Lisp_Object enc = ENCODE_FILE (path);
  char *err = NULL;
  if (!cmacs_libregnum_render_ctx_snapshot_png (
        cmacs_libregnum_view_get_render_ctx (v), SSDATA (enc), &err))
    {
      Lisp_Object m = build_string (err ? err : "snapshot failed");
      g_free (err);
      xsignal1 (Qcmacs_gnuseye_error, m);
    }
  return Qt;
}

DEFUN ("cmacs-gnuseye-add-coastline", Fcmacs_gnuseye_add_coastline,
       Scmacs_gnuseye_add_coastline, 3, 6, 0,
       doc: /* Add one coastline polyline to BUFFER's globe.
LATS and LONS are equal-length vectors of degrees.  COLOR is a packed
integer 0xRRGGBBAA (default a land tan).  Coastlines are drawn in the
globe's own lat/lon convention, so they always align with the markers,
and persist across marker refreshes.  WIDTH is in pixels (default 1.2).
A number FADE hides the line while the camera is farther than that from
the globe's centre (the surface is at 6.4), for detail that is only
clutter from afar.  */)
  (Lisp_Object buffer, Lisp_Object lats, Lisp_Object lons, Lisp_Object color,
   Lisp_Object width, Lisp_Object fade)
{
  if (!NILP (width))
    CHECK_NUMBER (width);
  if (!NILP (fade))
    CHECK_NUMBER (fade);
  CHECK_BUFFER (buffer);
  if (!VECTORP (lats) || !VECTORP (lons)) return Qnil;
  ptrdiff_t n = ASIZE (lats);
  if (ASIZE (lons) < n) n = ASIZE (lons);
  for (ptrdiff_t i = 0; i < n; i++)
    {
      CHECK_NUMBER (AREF (lats, i));
      CHECK_NUMBER (AREF (lons, i));
    }
  if (n < 2) return Qnil;
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  unsigned int rgba = 0xd2c39bffu;            /* land tan default */
  if (FIXNUMP (color)) rgba = (unsigned int) XFIXNUM (color);
  double *la = xmalloc (sizeof (double) * n);
  double *lo = xmalloc (sizeof (double) * n);
  for (ptrdiff_t i = 0; i < n; i++)
    {
      la[i] = XFLOATINT (AREF (lats, i));
      lo[i] = XFLOATINT (AREF (lons, i));
    }
  cmacs_gnuseye_add_coastline (cmacs_libregnum_view_get_render_ctx (v),
                              la, lo, (int) n, rgba,
                              NILP (width) ? 0.0 : XFLOATINT (width),
                              NILP (fade) ? 0.0 : XFLOATINT (fade));
  xfree (la); xfree (lo);
  return Qt;
}

DEFUN ("cmacs-gnuseye-clear-coastlines", Fcmacs_gnuseye_clear_coastlines,
       Scmacs_gnuseye_clear_coastlines, 1, 1, 0,
       doc: /* Remove BUFFER's globe coastline overlay.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (v)
    cmacs_gnuseye_clear_coastlines (cmacs_libregnum_view_get_render_ctx (v));
  return Qt;
}

DEFUN ("cmacs-gnuseye-add-polygon", Fcmacs_gnuseye_add_polygon,
       Scmacs_gnuseye_add_polygon, 3, 5, 0,
       doc: /* Add a filled translucent polygon to BUFFER's globe.
LATS and LONS are equal-length vectors of degrees forming the boundary ring.
COLOR is a packed integer 0xRRGGBBAA (a moderate alpha gives a see-through
wash; default a light blue wash).  When PERSISTENT is non-nil the fill
survives marker refreshes (use for choropleth / aurora / AOIs and clear it
with `cmacs-gnuseye-clear-polygons' with PERSISTENT non-nil); otherwise it is
a per-tick fill cleared with the markers.  */)
  (Lisp_Object buffer, Lisp_Object lats, Lisp_Object lons, Lisp_Object color,
   Lisp_Object persistent)
{
  CHECK_BUFFER (buffer);
  if (!VECTORP (lats) || !VECTORP (lons)) return Qnil;
  ptrdiff_t n = ASIZE (lats);
  if (ASIZE (lons) < n) n = ASIZE (lons);
  for (ptrdiff_t i = 0; i < n; i++)
    {
      CHECK_NUMBER (AREF (lats, i));
      CHECK_NUMBER (AREF (lons, i));
    }
  if (n < 3) return Qnil;
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  unsigned int rgba = 0x6f93ba66u;             /* light blue wash default */
  if (FIXNUMP (color)) rgba = (unsigned int) XFIXNUM (color);
  double *la = xmalloc (sizeof (double) * n);
  double *lo = xmalloc (sizeof (double) * n);
  for (ptrdiff_t i = 0; i < n; i++)
    {
      la[i] = XFLOATINT (AREF (lats, i));
      lo[i] = XFLOATINT (AREF (lons, i));
    }
  cmacs_gnuseye_add_polygon (cmacs_libregnum_view_get_render_ctx (v),
                             la, lo, (int) n, rgba, !NILP (persistent));
  xfree (la); xfree (lo);
  return Qt;
}

DEFUN ("cmacs-gnuseye-clear-polygons", Fcmacs_gnuseye_clear_polygons,
       Scmacs_gnuseye_clear_polygons, 1, 2, 0,
       doc: /* Remove BUFFER's globe polygon fills.
With PERSISTENT non-nil, clear the persistent (choropleth/aurora) fills;
otherwise clear the per-tick fills (also cleared automatically on rebuild).  */)
  (Lisp_Object buffer, Lisp_Object persistent)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (v)
    cmacs_gnuseye_clear_polygons (cmacs_libregnum_view_get_render_ctx (v),
                                  !NILP (persistent));
  return Qt;
}

DEFUN ("cmacs-gnuseye-set-sun-time", Fcmacs_gnuseye_set_sun_time,
       Scmacs_gnuseye_set_sun_time, 1, 2, 0,
       doc: /* Set BUFFER's globe day/night terminator for TIME.
TIME is an Emacs time value (default: now).  Computes the real subsolar
point and points the globe shader's sun toward it, so the lit hemisphere
tracks the actual time of day.  No-op if the globe lacks the lit shader.  */)
  (Lisp_Object buffer, Lisp_Object time)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  double unix_s = NILP (time) ? (double) current_timespec ().tv_sec
                              : (double) lisp_time_argument (time).tv_sec;
  cmacs_gnuseye_set_sun_time (cmacs_libregnum_view_get_render_ctx (v), unix_s);
  eye_redraw (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-add-label", Fcmacs_gnuseye_add_label,
       Scmacs_gnuseye_add_label, 4, 6, 0,
       doc: /* Add a persistent map label TEXT at LAT, LON on BUFFER's globe.
COLOR is a packed integer 0xRRGGBBAA (default a soft white).  Labels show
only once the camera is zoomed in, and persist across marker refreshes.
Where two would touch, the one added first is shown.  A number REACH
hides the label while the camera is farther than that from the globe's
centre (the surface is at 6.4).  A flag at the same place comes and goes
with the label.  */)
  (Lisp_Object buffer, Lisp_Object lat, Lisp_Object lon, Lisp_Object text,
   Lisp_Object color, Lisp_Object reach)
{
  if (!NILP (reach))
    CHECK_NUMBER (reach);
  CHECK_NUMBER (lat);
  CHECK_NUMBER (lon);

  CHECK_BUFFER (buffer);
  CHECK_STRING (text);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  double x, y, z;
  cmacs_gnuseye_project (XFLOATINT (lat), XFLOATINT (lon), 20000.0, &x, &y, &z);
  unsigned int rgba = FIXNUMP (color) ? (unsigned int) XFIXNUM (color)
                                      : 0xf0f0f0ffu;
  Lisp_Object enc = ENCODE_UTF_8 (text);
  CmacsLibregnumRenderCtx *ctx = cmacs_libregnum_view_get_render_ctx (v);
  cmacs_libregnum_render_ctx_add_map_label (
    ctx, (float) x, (float) y, (float) z, SSDATA (enc),
    (rgba >> 24) & 0xff, (rgba >> 16) & 0xff, (rgba >> 8) & 0xff);
  if (!NILP (reach))
    cmacs_libregnum_render_ctx_map_label_set_reach
      (ctx, cmacs_libregnum_render_ctx_map_label_count (ctx) - 1,
       XFLOATINT (reach));
  return Qt;
}

DEFUN ("cmacs-gnuseye-clear-labels", Fcmacs_gnuseye_clear_labels,
       Scmacs_gnuseye_clear_labels, 1, 1, 0,
       doc: /* Remove BUFFER's globe map labels.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (v)
    cmacs_libregnum_render_ctx_clear_map_labels (
      cmacs_libregnum_view_get_render_ctx (v));
  return Qt;
}

DEFUN ("cmacs-gnuseye-label-count", Fcmacs_gnuseye_label_count,
       Scmacs_gnuseye_label_count, 1, 1, 0,
       doc: /* Return the number of map labels on BUFFER's globe.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return make_fixnum (0);
  return make_fixnum (cmacs_libregnum_render_ctx_map_label_count (
                        cmacs_libregnum_view_get_render_ctx (v)));
}

DEFUN ("cmacs-gnuseye-view-center", Fcmacs_gnuseye_view_center,
       Scmacs_gnuseye_view_center, 1, 1, 0,
       doc: /* Return (LAT LON DISTANCE) for BUFFER's globe camera.
LAT/LON are the sub-camera point (centre of the visible hemisphere) and
DISTANCE is the camera's distance from the globe centre (a zoom measure),
handy for scoping a regional data fetch to what the user is viewing.
Returns nil if BUFFER has no globe.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  double px, py, pz, tx, ty, tz, fov, lat, lon, alt;
  cmacs_libregnum_render_ctx_get_camera_state (
    cmacs_libregnum_view_get_render_ctx (v),
    &px, &py, &pz, &tx, &ty, &tz, &fov);
  gnuseye_xyz_to_latlon (px, py, pz, &lat, &lon, &alt);
  double dist = sqrt (px * px + py * py + pz * pz);
  return list3 (make_float (lat), make_float (lon), make_float (dist));
}

DEFUN ("cmacs-gnuseye-screen-to-globe", Fcmacs_gnuseye_screen_to_globe,
       Scmacs_gnuseye_screen_to_globe, 3, 3, 0,
       doc: /* Return (LAT LON) under view pixel (VX, VY) on BUFFER's globe.
VX/VY are view-local pixels (as delivered by the click hook).  Casts the
camera ray through the pixel and intersects the globe; returns nil if the
pixel is off the globe.  */)
  (Lisp_Object buffer, Lisp_Object vx, Lisp_Object vy)
{
  CHECK_NUMBER (vx);
  CHECK_NUMBER (vy);

  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  int vw = 0, vh = 0;
  cmacs_libregnum_view_get_size (v, &vw, &vh);
  double lat = 0, lon = 0;
  if (cmacs_gnuseye_screen_to_globe (cmacs_libregnum_view_get_render_ctx (v),
                                     XFLOATINT (vx), XFLOATINT (vy), vw, vh,
                                     &lat, &lon))
    return list2 (make_float (lat), make_float (lon));
  return Qnil;
}

DEFUN ("cmacs-gnuseye-clear-bodies", Fcmacs_gnuseye_clear_bodies,
       Scmacs_gnuseye_clear_bodies, 1, 1, 0,
       doc: /* Remove all textured celestial body models from BUFFER.
Called when the celestial layers disable (their textured spheres persist
across marker rebuilds, so the marker clear alone leaves them behind).  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  cmacs_gnuseye_clear_bodies (cmacs_libregnum_view_get_render_ctx (v));
  eye_redraw (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-convert-image", Fcmacs_gnuseye_convert_image,
       Scmacs_gnuseye_convert_image, 2, 2, 0,
       doc: /* Convert image file SRC to PNG at DST (via gdk-pixbuf).
Used by the celestial texture fetcher: planet maps are published as JPEG,
which the bundled renderer cannot read.  Returns t on success.  */)
  (Lisp_Object src, Lisp_Object dst)
{
  CHECK_STRING (src);
  CHECK_STRING (dst);
  Lisp_Object s = ENCODE_FILE (Fexpand_file_name (src, Qnil));
  Lisp_Object d = ENCODE_FILE (Fexpand_file_name (dst, Qnil));
  return cmacs_gnuseye_convert_image_to_png (SSDATA (s), SSDATA (d))
    ? Qt : Qnil;
}

DEFUN ("cmacs-gnuseye-orbit-point", Fcmacs_gnuseye_orbit_point,
       Scmacs_gnuseye_orbit_point, 5, 6, 0,
       doc: /* Orbit BUFFER's camera around the point at LAT LON ALT-M.
RADIUS is the focused body's world radius: the camera stands back ~6
radii on the side the Sun shines on, drag-orbit revolves around the BODY, and zoom approaches the body asymptotically (floor just
outside its surface).  Any fly-to / home / deselect restores the normal
Earth orbit.  With ANIMATE non-nil the camera flies there.  */)
  (Lisp_Object buffer, Lisp_Object lat, Lisp_Object lon, Lisp_Object alt_m,
   Lisp_Object radius, Lisp_Object animate)
{
  CHECK_NUMBER (radius);
  CHECK_NUMBER (lat);
  CHECK_NUMBER (lon);
  CHECK_NUMBER (alt_m);

  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  CmacsLibregnumRenderCtx *r = cmacs_libregnum_view_get_render_ctx (v);
  double br = XFLOATINT (radius);
  if (br < 0.05) br = 0.05;
  double px, py, pz;
  cmacs_gnuseye_project (XFLOATINT (lat), XFLOATINT (lon),
                         XFLOATINT (alt_m), &px, &py, &pz);
  double plen = sqrt (px*px + py*py + pz*pz);
  if (plen < 1e-9) return Qnil;
  double back = 6.0 * br;
  flight_end ();
  /* Out from the Earth, which puts it in the background -- but for most
     bodies that is the night side.  Swing over to the lit one, short of
     straight on, so that there is some shadow to see the shape by. */
  double dir[3] = { px / plen, py / plen, pz / plen }, sun[3], sl = 0.0;
  cmacs_gnuseye_sun_position (sun);
  sun[0] -= px; sun[1] -= py; sun[2] -= pz;
  sl = sqrt (sun[0]*sun[0] + sun[1]*sun[1] + sun[2]*sun[2]);
  if (sl > br * 1.5)                    /* not the Sun itself */
    {
      double side[3], along, n = 0.0;
      int i;
      for (i = 0; i < 3; i++) sun[i] /= sl;
      along = dir[0]*sun[0] + dir[1]*sun[1] + dir[2]*sun[2];
      for (i = 0; i < 3; i++)
        {
          side[i] = dir[i] - along * sun[i];
          n += side[i] * side[i];
        }
      n = sqrt (n);
      for (i = 0; i < 3 && n > 1e-3; i++)
        dir[i] = 0.78 * sun[i] + 0.62 * side[i] / n;
    }
  double cx = px + back * dir[0];
  double cy = py + back * dir[1];
  double cz = pz + back * dir[2];
  double from[7];
  flight_camera (r, from);
  cmacs_libregnum_render_ctx_set_camera_state (r, cx, cy, cz, px, py, pz,
                                               from[6] > 0 ? from[6] : 45.0);
  cmacs_libregnum_render_ctx_set_focus_min (r, br * 1.35);
  if (!NILP (animate))
    flight_start (v, from);
  eye_redraw (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-zoom", Fcmacs_gnuseye_zoom, Scmacs_gnuseye_zoom,
       2, 2, 0,
       doc: /* Zoom BUFFER's globe camera by TICKS (positive = in).
Each tick consumes a fraction of the camera's remaining altitude above the
surface, so zoom refines as you approach and can never pass through the
globe.  */)
  (Lisp_Object buffer, Lisp_Object ticks)
{
  CHECK_NUMBER (ticks);

  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  cmacs_libregnum_render_ctx_zoom_camera (
    cmacs_libregnum_view_get_render_ctx (v), XFLOATINT (ticks));
  eye_redraw (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-set-projection", Fcmacs_gnuseye_set_projection,
       Scmacs_gnuseye_set_projection, 2, 2, 0,
       doc: /* Set BUFFER's globe projection: FLAT non-nil = 2D flat map,
nil = 3D globe.  Rebuilds the background and repositions the camera; the
caller should reload the map overlay and re-render markers.  */)
  (Lisp_Object buffer, Lisp_Object flat)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  flight_end ();
  cmacs_gnuseye_set_projection (cmacs_libregnum_view_get_render_ctx (v),
                                !NILP (flat));
  eye_mark_stale (v);
  eye_redraw (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-flat-p", Fcmacs_gnuseye_flat_p, Scmacs_gnuseye_flat_p,
       1, 1, 0, doc: /* Return t when BUFFER's globe is in 2D flat-map mode.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  return (v && cmacs_gnuseye_flat_p (cmacs_libregnum_view_get_render_ctx (v)))
         ? Qt : Qnil;
}

DEFUN ("cmacs-gnuseye-add-flag", Fcmacs_gnuseye_add_flag,
       Scmacs_gnuseye_add_flag, 4, 5, 0,
       doc: /* Add a country flag billboard at LAT, LON on BUFFER's globe.
FLAG-PATH is a PNG image; SIZE is the billboard size in world units
(default 0.25).  Flags face the camera and show only when zoomed in.
Returns t on success, nil if the image could not be loaded.  */)
  (Lisp_Object buffer, Lisp_Object lat, Lisp_Object lon, Lisp_Object flag_path,
   Lisp_Object size)
{
  if (!NILP (size))
    CHECK_NUMBER (size);
  CHECK_NUMBER (lat);
  CHECK_NUMBER (lon);

  CHECK_BUFFER (buffer);
  CHECK_STRING (flag_path);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  Lisp_Object enc = ENCODE_FILE (flag_path);
  double sz = NILP (size) ? 0.25 : XFLOATINT (size);
  int rc = cmacs_gnuseye_add_flag (cmacs_libregnum_view_get_render_ctx (v),
                                   XFLOATINT (lat), XFLOATINT (lon),
                                   SSDATA (enc), sz);
  return rc == 0 ? Qt : Qnil;
}

DEFUN ("cmacs-gnuseye-clear-flags", Fcmacs_gnuseye_clear_flags,
       Scmacs_gnuseye_clear_flags, 1, 1, 0,
       doc: /* Remove BUFFER's globe country flags.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (v) cmacs_gnuseye_clear_flags (cmacs_libregnum_view_get_render_ctx (v));
  return Qt;
}

DEFUN ("cmacs-gnuseye-flag-count", Fcmacs_gnuseye_flag_count,
       Scmacs_gnuseye_flag_count, 1, 1, 0,
       doc: /* Return the number of flag billboards on BUFFER's globe.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return make_fixnum (0);
  return make_fixnum (cmacs_libregnum_render_ctx_billboard_count (
                        cmacs_libregnum_view_get_render_ctx (v)));
}

/* WHICH (a symbol) as a map of the globe, or a signal. */
static CmacsGnuseyeMap
eye_map (Lisp_Object which)
{
  static const struct { const char *name; CmacsGnuseyeMap map; } names[] = {
    { "day", CMACS_GNUSEYE_MAP_DAY }, { "night", CMACS_GNUSEYE_MAP_NIGHT },
    { "clouds", CMACS_GNUSEYE_MAP_CLOUDS }, { "sky", CMACS_GNUSEYE_MAP_SKY },
    { "ring", CMACS_GNUSEYE_MAP_RING } };

  CHECK_SYMBOL (which);
  for (int i = 0; i < countof (names); i++)
    if (strcmp (SSDATA (SYMBOL_NAME (which)), names[i].name) == 0)
      return names[i].map;
  xsignal2 (Qcmacs_gnuseye_error, build_string ("No such map"), which);
}

DEFUN ("cmacs-gnuseye-set-map", Fcmacs_gnuseye_set_map,
       Scmacs_gnuseye_set_map, 3, 3, 0,
       doc: /* Show the equirectangular image PATH as map WHICH of BUFFER's globe.
WHICH is `day', `night' (city lights, shown on the dark side), `clouds'
(brightness is cloud), `sky' (stars and Milky Way, in galactic
coordinates) or `ring' (Saturn's rings, a radial strip; used from the
next time Saturn is drawn).  PATH may be JPEG or PNG, of any size; it is
decoded and scaled down in the background, and what was shown before
stays until it is ready.  A nil PATH takes the map off.  Returns t, or
nil when PATH is not an image or BUFFER has no globe.  */)
  (Lisp_Object buffer, Lisp_Object which, Lisp_Object path)
{
  CHECK_BUFFER (buffer);
  CmacsGnuseyeMap map = eye_map (which);
  Lisp_Object enc = Qnil;
  if (!NILP (path))
    {
      CHECK_STRING (path);
      enc = ENCODE_FILE (Fexpand_file_name (path, Qnil));
    }
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v) return Qnil;
  if (!cmacs_gnuseye_globe_set_map (cmacs_libregnum_view_get_render_ctx (v),
                                    map, NILP (enc) ? NULL : SSDATA (enc)))
    return Qnil;
  eye_redraw (v);
  return Qt;
}

DEFUN ("cmacs-gnuseye-map", Fcmacs_gnuseye_map, Scmacs_gnuseye_map, 2, 2, 0,
       doc: /* Return the file shown as map WHICH of BUFFER's globe, or nil.
WHICH is as for `cmacs-gnuseye-set-map'.  A file still being decoded
counts; see `cmacs-gnuseye-maps-pending'.  */)
  (Lisp_Object buffer, Lisp_Object which)
{
  CHECK_BUFFER (buffer);
  CmacsGnuseyeMap map = eye_map (which);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  const char *p = v ? cmacs_gnuseye_globe_get_map
                        (cmacs_libregnum_view_get_render_ctx (v), map) : NULL;
  return p ? DECODE_FILE (build_unibyte_string (p)) : Qnil;
}

DEFUN ("cmacs-gnuseye-maps-pending", Fcmacs_gnuseye_maps_pending,
       Scmacs_gnuseye_maps_pending, 0, 0, 0,
       doc: /* Return how many globe and planet maps are still being loaded.  */)
  (void)
{
  return make_fixnum (cmacs_gnuseye_maps_pending ());
}

DEFUN ("cmacs-gnuseye-set-appearance", Fcmacs_gnuseye_set_appearance,
       Scmacs_gnuseye_set_appearance, 1, 2, 0,
       doc: /* Change how BUFFER's globe is drawn, and return how it is drawn now.
PLIST may have
  :night-floor  brightness of the unlit side, 0 to 1
  :city-lights  strength of the city lights, 0 is off
  :clouds       opacity of the cloud map, 0 to 1
  :atmosphere   strength of the haze at the limb, 0 is off
  :stars        brightness of the sky, 0 is off
  :max-texture  widest map to keep, in texels (applies to maps loaded
                from now on)
and whatever it leaves out stays.  The value is a plist of all of them.
BUFFER nil only sets them, for the next globe.  */)
  (Lisp_Object buffer, Lisp_Object plist)
{
  CmacsGnuseyeAppearance a;
  CmacsLibregnumView *v = NULL;
  struct { const char *key; float *val; double max; } f[] = {
    { ":night-floor", &a.night_floor, 1.0 },
    { ":city-lights", &a.city_lights, 4.0 },
    { ":clouds", &a.clouds, 1.0 },
    { ":atmosphere", &a.atmosphere, 3.0 },
    { ":stars", &a.stars, 8.0 } };
  Lisp_Object out = Qnil, n;

  if (!NILP (buffer))
    {
      CHECK_BUFFER (buffer);
      v = cmacs_libregnum_view_for_buffer (buffer);
    }
  cmacs_gnuseye_get_appearance (&a);
  for (int i = 0; i < countof (f); i++)
    {
      n = plist_get (plist, intern_c_string (f[i].key));
      if (NILP (n)) continue;
      CHECK_NUMBER (n);
      *f[i].val = (float) CLAMP (XFLOATINT (n), 0.0, f[i].max);
    }
  n = plist_get (plist, intern_c_string (":max-texture"));
  if (!NILP (n))
    {
      CHECK_FIXNAT (n);
      a.max_texture = (int) CLAMP (XFIXNUM (n), 256, 16384);
    }
  if (!NILP (plist))
    {
      cmacs_gnuseye_set_appearance
        (v ? cmacs_libregnum_view_get_render_ctx (v) : NULL, &a);
      eye_redraw (v);
    }
  out = list2 (intern_c_string (":max-texture"), make_fixnum (a.max_texture));
  for (int i = countof (f) - 1; i >= 0; i--)
    out = Fcons (intern_c_string (f[i].key),
                 Fcons (make_float ((double) *f[i].val), out));
  return out;
}

void
syms_of_cmacs_gnuseye_defuns (void)
{
  DEFSYM (Qcmacs_gnuseye_error, "cmacs-gnuseye-error");
  Fput (Qcmacs_gnuseye_error, Qerror_conditions,
        list2 (Qcmacs_gnuseye_error, Qerror));
  Fput (Qcmacs_gnuseye_error, Qerror_message,
        build_string ("GNU's Eye error"));

  QCge_id         = intern_c_string (":id");
  QCge_lat        = intern_c_string (":lat");
  QCge_lon        = intern_c_string (":lon");
  QCge_alt        = intern_c_string (":alt");
  QCge_heading    = intern_c_string (":heading");
  QCge_scale      = intern_c_string (":scale");
  QCge_kind       = intern_c_string (":kind");
  QCge_color      = intern_c_string (":color");
  QCge_label      = intern_c_string (":label");
  QCge_label_mode = intern_c_string (":label-mode");
  QCge_trail      = intern_c_string (":trail");
  QCge_polygon    = intern_c_string (":polygon");
  QCge_texture = intern_c_string (":texture");
  staticpro (&QCge_id);
  staticpro (&QCge_lat);
  staticpro (&QCge_lon);
  staticpro (&QCge_alt);
  staticpro (&QCge_heading);
  staticpro (&QCge_scale);
  staticpro (&QCge_kind);
  staticpro (&QCge_color);
  staticpro (&QCge_label);
  staticpro (&QCge_label_mode);
  staticpro (&QCge_trail);
  staticpro (&QCge_polygon);
  staticpro (&QCge_texture);

  Vcmacs_gnuseye__layers = Qnil;
  staticpro (&Vcmacs_gnuseye__layers);

  defsubr (&Scmacs_gnuseye_supported_p);
  defsubr (&Scmacs_gnuseye_attach);
  defsubr (&Scmacs_gnuseye_detach);
  defsubr (&Scmacs_gnuseye_attached_p);
  defsubr (&Scmacs_gnuseye_set_entities);
  defsubr (&Scmacs_gnuseye_clear_layer);
  defsubr (&Scmacs_gnuseye_entity_at);
  defsubr (&Scmacs_gnuseye_fly_to);
  defsubr (&Scmacs_gnuseye_set_spin);
  defsubr (&Scmacs_gnuseye_redraw);
  defsubr (&Scmacs_gnuseye_snapshot);
  defsubr (&Scmacs_gnuseye_add_coastline);
  defsubr (&Scmacs_gnuseye_clear_coastlines);
  defsubr (&Scmacs_gnuseye_add_polygon);
  defsubr (&Scmacs_gnuseye_clear_polygons);
  defsubr (&Scmacs_gnuseye_set_sun_time);
  defsubr (&Scmacs_gnuseye_add_label);
  defsubr (&Scmacs_gnuseye_clear_labels);
  defsubr (&Scmacs_gnuseye_label_count);
  defsubr (&Scmacs_gnuseye_add_flag);
  defsubr (&Scmacs_gnuseye_clear_flags);
  defsubr (&Scmacs_gnuseye_flag_count);
  defsubr (&Scmacs_gnuseye_view_center);
  defsubr (&Scmacs_gnuseye_screen_to_globe);
  defsubr (&Scmacs_gnuseye_set_projection);
  defsubr (&Scmacs_gnuseye_flat_p);
  defsubr (&Scmacs_gnuseye_zoom);
  defsubr (&Scmacs_gnuseye_orbit_point);
  defsubr (&Scmacs_gnuseye_clear_bodies);
  defsubr (&Scmacs_gnuseye_convert_image);
  defsubr (&Scmacs_gnuseye_set_map);
  defsubr (&Scmacs_gnuseye_map);
  defsubr (&Scmacs_gnuseye_maps_pending);
  defsubr (&Scmacs_gnuseye_set_appearance);
}

#endif /* HAVE_CMACS_GNUSEYE */
