/* cmacs-gnuseye-overlay-render.c --- weather overlay channels (render half).
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Draped raster weather for the GNU's Eye globe: named channels (radar,
 * clouds, ...) whose frames are composed on the CPU -- decode tiles
 * (gdk-pixbuf), paste onto an equirect (or web-mercator, reprojected)
 * canvas, optional luminance->alpha for opaque IR imagery -- and cached
 * as premultiplied equirect RGBA frames under a tag.
 *
 * Display model: the enabled channels are composited in ascending z-order
 * into ONE equirect map, which the globe's fragment shader lays over the
 * day/night imagery.  The base imagery is never touched, the terminator
 * applies to the weather, the drape turns with the globe by construction,
 * and markers/polygons/labels draw over it exactly as they do over
 * geography.  With one channel showing -- the usual case, and the animated
 * one -- its frame IS the map: a step of the radar loop is one texture
 * upload, and its opacity a uniform.
 *
 * Premultiplied, because the map is filtered: between a green echo and
 * the nothing beside it (transparent BLACK) a straight-alpha map
 * interpolates to dark green, a dirty outline round every shower.
 *
 * Translation-unit firewall: a render-half TU like cmacs-gnuseye-globe.c
 * -- includes <libregnum.h>, NEVER lisp.h.  All GL work happens in DEFUN
 * context, i.e. on the main thread where the raylib GL context is
 * current.
 *
 * Lifetime: all channel state hangs off the background GrlModel as
 * qdata, so a globe rebuild (projection flip) or view teardown frees it
 * automatically. */

#include <config.h>

#ifdef HAVE_CMACS_GNUSEYE

#include "cmacs-gnuseye-overlay.h"
#include "cmacs-gnuseye-globe.h"
#include "cmacs-gnuseye-geomath.h"
#include "cmacs-libregnum-render.h"
#include <gdk-pixbuf/gdk-pixbuf.h>

#include <libregnum.h>
#include <glib.h>
#include <math.h>
#include <string.h>

#include "cmacs-gnuseye-render-internal.h"

#define WX_QDATA_KEY        "gnuseye-wx-overlays"
#define WX_DEFAULT_CACHE    (160 * 1024 * 1024)   /* 20 frames */
#define WX_MAX_CANVAS       8192
#define WX_MERC_MAX_LAT     85.05112878

/* The map: as wide as the radar's zoom-3 tiles. */
#define WX_W 2048
#define WX_H 1024
#define WX_BYTES ((gsize) WX_W * WX_H * 4)

/* Per-channel state: cached frames + display parameters. */
typedef struct
{
  gchar      *name;
  double      z_order;           /* higher composites over lower */
  double      alpha;             /* 0..1 opacity multiplier */
  gboolean    enabled;
  GHashTable *frames;            /* gchar* tag -> GBytes (WX_BYTES) */
  GQueue      lru;               /* gchar* tags, most recent at head */
  gsize       cache_bytes;
  gsize       cache_cap;
  gchar      *current_tag;       /* frame being displayed, or NULL */
} GnuseyeWxChannel;

/* Per-globe holder. */
typedef struct
{
  CmacsGnuseyeTex *tex;          /* what the globe shader samples */
  GBytes    *shown;              /* the frame TEX holds, if it holds one */
  GPtrArray *channels;           /* GnuseyeWxChannel*, owned */
} GnuseyeWxState;

static void
wx_channel_free (gpointer p)
{
  GnuseyeWxChannel *c = p;
  if (!c) return;
  g_free (c->name);
  if (c->frames) g_hash_table_destroy (c->frames);
  g_queue_clear_full (&c->lru, g_free);
  g_free (c->current_tag);
  g_free (c);
}

static void
wx_state_free (gpointer p)
{
  GnuseyeWxState *s = p;
  if (!s) return;
  if (s->shown) g_bytes_unref (s->shown);
  if (s->channels) g_ptr_array_unref (s->channels);
  cmacs_gnuseye_tex_unref (s->tex);
  g_free (s);
}

/* The state rides the background model as qdata, so it dies with the
 * globe (rebuild or view teardown) -- no process-static weather state. */
static GnuseyeWxState *
wx_state (CmacsLibregnumRenderCtx *r, gboolean create)
{
  GrlModel *m = r ? cmacs_libregnum_render_ctx_get_background_model (r)
                  : NULL;
  if (!m) return NULL;
  GnuseyeWxState *s = g_object_get_data (G_OBJECT (m), WX_QDATA_KEY);
  if (!s && create)
    {
      s = g_new0 (GnuseyeWxState, 1);
      s->tex = cmacs_gnuseye_tex_new ();
      s->channels = g_ptr_array_new_with_free_func (wx_channel_free);
      g_object_set_data_full (G_OBJECT (m), WX_QDATA_KEY, s, wx_state_free);
    }
  return s;
}

static GnuseyeWxChannel *
wx_find (CmacsLibregnumRenderCtx *r, const char *name)
{
  GnuseyeWxState *s = wx_state (r, FALSE);
  if (!s || !name) return NULL;
  for (guint i = 0; i < s->channels->len; i++)
    {
      GnuseyeWxChannel *c = g_ptr_array_index (s->channels, i);
      if (g_strcmp0 (c->name, name) == 0) return c;
    }
  return NULL;
}

/* ── Composite + upload ─────────────────────────────────────────────── */

/* C's frame, if it is to be seen. */
static GBytes *
wx_visible (GnuseyeWxChannel *c)
{
  if (!c->enabled || c->alpha <= 0.0 || !c->current_tag) return NULL;
  return g_hash_table_lookup (c->frames, c->current_tag);
}

/* Bring the globe's weather map up to date with the channels. */
static void
wx_recomposite (CmacsLibregnumRenderCtx *r)
{
  GnuseyeWxState *s = wx_state (r, FALSE);
  GnuseyeWxChannel *only = NULL;
  guint n, i, j, seen = 0;
  guint8 *out;

  if (!s) return;
  n = s->channels->len;
  for (i = 0; i < n; i++)
    {
      GnuseyeWxChannel *c = g_ptr_array_index (s->channels, i);
      if (wx_visible (c)) { seen++; only = c; }
    }
  if (seen == 0)
    {
      cmacs_gnuseye_globe_set_weather (r, NULL, 0.0f);
      return;
    }
  if (seen == 1)
    {
      GBytes *fb = wx_visible (only);
      if (s->shown != fb)
        {
          cmacs_gnuseye_tex_upload_rgba (s->tex, g_bytes_get_data (fb, NULL),
                                         WX_W, WX_H);
          if (s->shown) g_bytes_unref (s->shown);
          s->shown = g_bytes_ref (fb);
        }
      cmacs_gnuseye_globe_set_weather (r, s->tex, (float) only->alpha);
      return;
    }

  /* Ascending z-order (stable insertion sort over a handful). */
  for (i = 1; i < n; i++)
    for (j = i; j > 0; j--)
      {
        GnuseyeWxChannel *a = g_ptr_array_index (s->channels, j - 1);
        GnuseyeWxChannel *b = g_ptr_array_index (s->channels, j);
        if (a->z_order <= b->z_order) break;
        s->channels->pdata[j - 1] = b;
        s->channels->pdata[j] = a;
      }

  out = g_malloc0 (WX_BYTES);
  for (i = 0; i < n; i++)
    {
      GnuseyeWxChannel *c = g_ptr_array_index (s->channels, i);
      GBytes *fb = wx_visible (c);
      const guint8 *sp;
      guint8 *dp = out;
      int al;
      gsize k;

      if (!fb) continue;
      sp = g_bytes_get_data (fb, NULL);
      al = (int) (c->alpha * 256.0 + 0.5);
      for (k = 0; k < WX_BYTES; k += 4, sp += 4, dp += 4)
        {
          int keep;
          if (sp[3] == 0) continue;
          keep = 256 - ((sp[3] * al) >> 8);
          dp[0] = (guint8) MIN (255, (sp[0] * al + dp[0] * keep) >> 8);
          dp[1] = (guint8) MIN (255, (sp[1] * al + dp[1] * keep) >> 8);
          dp[2] = (guint8) MIN (255, (sp[2] * al + dp[2] * keep) >> 8);
          dp[3] = (guint8) MIN (255, (sp[3] * al + dp[3] * keep) >> 8);
        }
    }
  cmacs_gnuseye_tex_upload_rgba (s->tex, out, WX_W, WX_H);
  g_clear_pointer (&s->shown, g_bytes_unref);
  g_free (out);
  cmacs_gnuseye_globe_set_weather (r, s->tex, 1.0f);
}

/* ── Channel lifecycle ──────────────────────────────────────────────── */

gboolean
cmacs_gnuseye_overlay_ensure (CmacsLibregnumRenderCtx *r, const char *name,
                              double radius_scale, int tex_w, int tex_h,
                              gint64 cache_bytes)
{
  (void) tex_w; (void) tex_h;   /* every frame is WX_W x WX_H */
  if (!r || !name || !*name) return FALSE;
  if (!cmacs_gnuseye_built_p (r)) return FALSE;
  /* Draped rasters are for the globe; the flat map is a quick look. */
  if (cmacs_gnuseye_flat_p (r)) return FALSE;

  GnuseyeWxState *s = wx_state (r, TRUE);
  if (!s) return FALSE;

  GnuseyeWxChannel *c = wx_find (r, name);
  if (c)
    {
      if (cache_bytes > 0) c->cache_cap = (gsize) cache_bytes;
      if (radius_scale > 0.0) c->z_order = radius_scale;
      return TRUE;                        /* idempotent */
    }
  c = g_new0 (GnuseyeWxChannel, 1);
  c->name = g_strdup (name);
  c->z_order = radius_scale > 0.0 ? radius_scale : 1.0;
  c->alpha = 1.0;
  c->enabled = TRUE;
  c->frames = g_hash_table_new_full (g_str_hash, g_str_equal, g_free,
                                     (GDestroyNotify) g_bytes_unref);
  g_queue_init (&c->lru);
  c->cache_cap = cache_bytes > 0 ? (gsize) cache_bytes
                                 : (gsize) WX_DEFAULT_CACHE;
  g_ptr_array_add (s->channels, c);
  return TRUE;
}

gboolean
cmacs_gnuseye_overlay_exists_p (CmacsLibregnumRenderCtx *r, const char *name)
{
  return wx_find (r, name) != NULL;
}

void
cmacs_gnuseye_overlay_clear (CmacsLibregnumRenderCtx *r, const char *name)
{
  GnuseyeWxState *s = wx_state (r, FALSE);
  if (!s) return;
  if (name)
    {
      for (guint i = 0; i < s->channels->len; i++)
        {
          GnuseyeWxChannel *c = g_ptr_array_index (s->channels, i);
          if (g_strcmp0 (c->name, name) == 0)
            {
              g_ptr_array_remove_index (s->channels, i);
              break;
            }
        }
    }
  else
    g_ptr_array_set_size (s->channels, 0);
  wx_recomposite (r);
}

gboolean
cmacs_gnuseye_overlay_set_alpha (CmacsLibregnumRenderCtx *r,
                                 const char *name, double alpha)
{
  GnuseyeWxChannel *c = wx_find (r, name);
  if (!c) return FALSE;
  if (alpha < 0.0) alpha = 0.0;
  if (alpha > 1.0) alpha = 1.0;
  c->alpha = alpha;
  wx_recomposite (r);
  return TRUE;
}

gboolean
cmacs_gnuseye_overlay_set_enabled (CmacsLibregnumRenderCtx *r,
                                   const char *name, gboolean enabled)
{
  GnuseyeWxChannel *c = wx_find (r, name);
  if (!c) return FALSE;
  c->enabled = enabled;
  wx_recomposite (r);
  return TRUE;
}

/* ── Compose pipeline ───────────────────────────────────────────────── */

/* Decode PATH into a tight, newly-allocated RGBA8 buffer. */
static guint8 *
wx_decode_rgba (const char *path, int *out_w, int *out_h)
{
  g_autoptr (GError) err = NULL;
  GdkPixbuf *pb = gdk_pixbuf_new_from_file (path, &err);
  if (!pb)
    {
      g_warning ("gnuseye overlay: cannot decode %s: %s", path,
                 err ? err->message : "?");
      return NULL;
    }
  if (!gdk_pixbuf_get_has_alpha (pb))
    {
      GdkPixbuf *a = gdk_pixbuf_add_alpha (pb, FALSE, 0, 0, 0);
      g_object_unref (pb);
      if (!a) return NULL;
      pb = a;
    }
  int w = gdk_pixbuf_get_width (pb), h = gdk_pixbuf_get_height (pb);
  int rs = gdk_pixbuf_get_rowstride (pb);
  const guint8 *px = gdk_pixbuf_read_pixels (pb);
  guint8 *tight = NULL;
  if (w > 0 && h > 0 && px)
    {
      tight = g_malloc ((gsize) w * (gsize) h * 4);
      for (int y = 0; y < h; y++)
        memcpy (tight + (gsize) y * w * 4, px + (gsize) y * rs,
                (gsize) w * 4);
      *out_w = w;
      *out_h = h;
    }
  g_object_unref (pb);
  return tight;
}

/* Paste SRC (sw x sh) onto CANVAS (cw x ch) at (dx,dy), nearest-scaled to
 * dw x dh (<= 0: source size), clipped to the canvas.  Replace, not
 * blend: tiles land on a disjoint grid. */
static void
wx_paste (guint8 *canvas, int cw, int ch,
          const guint8 *src, int sw, int sh,
          int dx, int dy, int dw, int dh)
{
  if (dw <= 0) dw = sw;
  if (dh <= 0) dh = sh;
  for (int y = 0; y < dh; y++)
    {
      int cy = dy + y;
      if (cy < 0 || cy >= ch) continue;
      int sy = (int) ((gint64) y * sh / dh);
      if (sy >= sh) sy = sh - 1;
      guint8 *crow = canvas + ((gsize) cy * cw) * 4;
      const guint8 *srow = src + ((gsize) sy * sw) * 4;
      if (dw == sw && dx >= 0 && dx + dw <= cw)
        {
          memcpy (crow + (gsize) dx * 4, srow, (gsize) dw * 4);
          continue;
        }
      for (int x = 0; x < dw; x++)
        {
          int cx = dx + x;
          if (cx < 0 || cx >= cw) continue;
          int sx = (int) ((gint64) x * sw / dw);
          if (sx >= sw) sx = sw - 1;
          memcpy (crow + (gsize) cx * 4, srow + (gsize) sx * 4, 4);
        }
    }
}

/* CANVAS (CW x CH, straight alpha) as a frame: equirect, WX_W x WX_H,
 * premultiplied, and smoothly resampled.  A MERCATOR canvas spans
 * +-85.0511 degrees; the polar bands beyond stay transparent. */
static guint8 *
wx_canvas_to_frame (const guint8 *canvas, int cw, int ch, gboolean mercator)
{
  guint8 *out = g_malloc0 (WX_BYTES);
  int x, y, k;
  int *cx = g_new (int, WX_W);          /* source column, 24.8 fixed */

  for (x = 0; x < WX_W; x++)
    cx[x] = (int) (((x + 0.5) / WX_W * cw - 0.5) * 256.0 + 256.0) - 256;
  for (y = 0; y < WX_H; y++)
    {
      double v = (y + 0.5) / WX_H, sy;
      const guint8 *r0, *r1;
      guint8 *d = out + (gsize) y * WX_W * 4;
      int y0, y1, fy;

      if (mercator)
        {
          double lat = 90.0 - v * 180.0, lr = lat * GNUSEYE_DEG2RAD;
          if (fabs (lat) > WX_MERC_MAX_LAT) continue;
          v = (1.0 - log (tan (M_PI / 4.0 + lr / 2.0)) / M_PI) / 2.0;
        }
      sy = CLAMP (v * ch - 0.5, 0.0, ch - 1.0);
      y0 = (int) sy;
      y1 = MIN (y0 + 1, ch - 1);
      fy = (int) ((sy - y0) * 256.0);
      r0 = canvas + (gsize) y0 * cw * 4;
      r1 = canvas + (gsize) y1 * cw * 4;
      for (x = 0; x < WX_W; x++, d += 4)
        {
          int fx = cx[x] & 255, a = 0;
          /* Round the world in longitude. */
          int x0 = ((cx[x] >> 8) + cw) % cw, x1 = (x0 + 1) % cw;
          const guint8 *p[4];
          int w[4], c[3] = { 0, 0, 0 };

          p[0] = r0 + (gsize) x0 * 4; w[0] = (256 - fx) * (256 - fy);
          p[1] = r0 + (gsize) x1 * 4; w[1] = fx * (256 - fy);
          p[2] = r1 + (gsize) x0 * 4; w[2] = (256 - fx) * fy;
          p[3] = r1 + (gsize) x1 * 4; w[3] = fx * fy;
          if (!(p[0][3] | p[1][3] | p[2][3] | p[3][3])) continue;
          for (k = 0; k < 4; k++)
            {
              int wa = ((w[k] + 128) >> 8) * p[k][3];
              a += wa;
              c[0] += (wa * p[k][0]) / 255;
              c[1] += (wa * p[k][1]) / 255;
              c[2] += (wa * p[k][2]) / 255;
            }
          d[0] = (guint8) MIN (255, c[0] >> 8);
          d[1] = (guint8) MIN (255, c[1] >> 8);
          d[2] = (guint8) MIN (255, c[2] >> 8);
          d[3] = (guint8) MIN (255, a >> 8);
        }
    }
  g_free (cx);
  return out;
}

/* Map luminance to alpha in place: opaque grayscale IR imagery becomes a
 * translucent cloud drape.  alpha01 = clamp((luma01 - LO) * GAIN); the
 * RGB is recoloured to TINT scaled by luminance (bright tops stay
 * bright), and the tint's own alpha scales the result. */
static void
wx_luma_alpha (guint8 *canvas, int cw, int ch,
               double lo, double gain, guint32 tint_rgba)
{
  guint8 tr = (tint_rgba >> 24) & 0xff, tg = (tint_rgba >> 16) & 0xff;
  guint8 tb = (tint_rgba >> 8) & 0xff,  ta = tint_rgba & 0xff;
  if (ta == 0) ta = 255;
  gsize n = (gsize) cw * ch;
  for (gsize i = 0; i < n; i++)
    {
      guint8 *p = canvas + i * 4;
      if (p[3] == 0) continue;
      double luma = (0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2]) / 255.0;
      double a01 = (luma - lo) * gain;
      if (a01 <= 0.0) { p[0] = p[1] = p[2] = p[3] = 0; continue; }
      if (a01 > 1.0) a01 = 1.0;
      p[0] = (guint8) (tr * luma);
      p[1] = (guint8) (tg * luma);
      p[2] = (guint8) (tb * luma);
      p[3] = (guint8) (a01 * (p[3] / 255.0) * ta);
    }
}

/* Evict least-recently-used frames over the cap, never the shown one. */
static void
wx_evict (GnuseyeWxChannel *c)
{
  while (c->cache_bytes > c->cache_cap && c->lru.length > 1)
    {
      GList *tail = c->lru.tail;
      gboolean removed = FALSE;
      while (tail)
        {
          gchar *tag = tail->data;
          GList *prev = tail->prev;
          if (g_strcmp0 (tag, c->current_tag) != 0)
            {
              GBytes *b = g_hash_table_lookup (c->frames, tag);
              if (b) c->cache_bytes -= g_bytes_get_size (b);
              g_hash_table_remove (c->frames, tag);
              g_queue_delete_link (&c->lru, tail);
              g_free (tag);
              removed = TRUE;
              break;
            }
          tail = prev;
        }
      if (!removed) break;                /* only the shown frame remains */
    }
}

/* Move TAG to the LRU head (it exists in the queue). */
static void
wx_touch (GnuseyeWxChannel *c, const char *tag)
{
  for (GList *l = c->lru.head; l; l = l->next)
    if (g_strcmp0 (l->data, tag) == 0)
      {
        gchar *str = l->data;
        g_queue_delete_link (&c->lru, l);
        g_queue_push_head (&c->lru, str);
        return;
      }
}

int
cmacs_gnuseye_overlay_compose_frame (CmacsLibregnumRenderCtx *r,
                                     const char *name, const char *tag,
                                     const CmacsGnuseyeTilePlace *tiles,
                                     int n_tiles,
                                     int canvas_w, int canvas_h,
                                     int projection,
                                     double luma_lo, double luma_gain,
                                     guint32 tint_rgba, gboolean show)
{
  GnuseyeWxState *s = wx_state (r, FALSE);
  GnuseyeWxChannel *c = wx_find (r, name);
  if (!s || !c || !tag || !*tag || !tiles || n_tiles <= 0) return 0;
  if (canvas_w <= 0) canvas_w = 1024;
  if (canvas_h <= 0) canvas_h = 512;
  if (canvas_w > WX_MAX_CANVAS) canvas_w = WX_MAX_CANVAS;
  if (canvas_h > WX_MAX_CANVAS) canvas_h = WX_MAX_CANVAS;

  guint8 *canvas = g_malloc0 ((gsize) canvas_w * (gsize) canvas_h * 4);
  int decoded = 0;
  for (int i = 0; i < n_tiles; i++)
    {
      const CmacsGnuseyeTilePlace *t = &tiles[i];
      if (!t->path || !*t->path) continue;
      int sw = 0, sh = 0;
      guint8 *px = wx_decode_rgba (t->path, &sw, &sh);
      if (!px) continue;                 /* missing tile: stays transparent */
      wx_paste (canvas, canvas_w, canvas_h, px, sw, sh,
                t->dst_x, t->dst_y, t->dst_w, t->dst_h);
      g_free (px);
      decoded++;
    }
  if (decoded == 0)
    {
      g_free (canvas);
      return 0;
    }

  if (luma_lo >= 0.0)
    wx_luma_alpha (canvas, canvas_w, canvas_h, luma_lo,
                   luma_gain > 0.0 ? luma_gain : 1.0, tint_rgba);

  gsize fsz = WX_BYTES;
  guint8 *frame = wx_canvas_to_frame
    (canvas, canvas_w, canvas_h,
     projection == CMACS_GNUSEYE_OVERLAY_MERCATOR);
  g_free (canvas);

  GBytes *fb = g_bytes_new_take (frame, fsz);
  GBytes *old = g_hash_table_lookup (c->frames, tag);
  if (old)
    {
      c->cache_bytes -= g_bytes_get_size (old);
      g_hash_table_remove (c->frames, tag);
      for (GList *l = c->lru.head; l; l = l->next)
        if (g_strcmp0 (l->data, tag) == 0)
          {
            g_free (l->data);
            g_queue_delete_link (&c->lru, l);
            break;
          }
    }
  g_hash_table_insert (c->frames, g_strdup (tag), fb);
  g_queue_push_head (&c->lru, g_strdup (tag));
  c->cache_bytes += fsz;
  wx_evict (c);

  if (show)
    {
      g_free (c->current_tag);
      c->current_tag = g_strdup (tag);
      wx_recomposite (r);
    }
  return decoded;
}

gboolean
cmacs_gnuseye_overlay_show_frame (CmacsLibregnumRenderCtx *r,
                                  const char *name, const char *tag)
{
  GnuseyeWxChannel *c = wx_find (r, name);
  if (!c || !tag) return FALSE;
  GBytes *b = g_hash_table_lookup (c->frames, tag);
  if (!b) return FALSE;
  wx_touch (c, tag);
  g_free (c->current_tag);
  c->current_tag = g_strdup (tag);
  wx_recomposite (r);
  return TRUE;
}

char **
cmacs_gnuseye_overlay_frame_tags (CmacsLibregnumRenderCtx *r,
                                  const char *name)
{
  GnuseyeWxChannel *c = wx_find (r, name);
  if (!c) return NULL;
  guint n = c->lru.length;
  char **out = g_new0 (char *, n + 1);
  guint i = 0;
  for (GList *l = c->lru.head; l && i < n; l = l->next)
    out[i++] = g_strdup (l->data);
  return out;
}

#endif /* HAVE_CMACS_GNUSEYE */
