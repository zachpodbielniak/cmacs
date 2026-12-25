/* cmacs-gnuseye-texture.c --- GNU's Eye map textures (render half).
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Planet maps are large: a 4096x2048 JPEG takes a few hundred
 * milliseconds to decode, and its mip chain is 43 MB.  Emacs's thread is
 * the editor's -- and under `--gowl' the desktop's -- so:
 *
 *   worker thread   decode (gdk-pixbuf), scale down to the size limit,
 *                   convert, build every mip level
 *   Emacs's thread  glTexSubImage2D, a few megabytes per idle callback,
 *                   then swap the finished texture in
 *
 * Until the swap the texture keeps what it had (the procedural globe, or
 * a smaller map), so nothing blinks.
 *
 * A CmacsGnuseyeTex is reference counted.  The one held by a load in
 * flight is what makes closing the globe meanwhile harmless: the load
 * finds itself the last owner and stops.
 *
 * Translation-unit firewall: a render-half TU -- <libregnum.h>, never
 * lisp.h. */

#include <config.h>

#ifdef HAVE_CMACS_GNUSEYE

#include "cmacs-gnuseye-globe.h"
#include <gdk-pixbuf/gdk-pixbuf.h>

#include <libregnum.h>
#include <raylib.h>
#include <glib.h>
#include <glib/gstdio.h>
#include <gio/gio.h>
#include <math.h>
#include <string.h>

#include <GL/gl.h>

#include "cmacs-gnuseye-render-internal.h"

/* cmacs-glib-loop.h is C-only, no lisp.h behind it. */
#include "cmacs-glib-loop.h"

#ifndef GL_CLAMP_TO_EDGE
#define GL_CLAMP_TO_EDGE 0x812F
#endif
#ifndef GL_TEXTURE_MAX_LEVEL
#define GL_TEXTURE_MAX_LEVEL 0x813D
#endif
#ifndef GL_TEXTURE_SWIZZLE_RGBA
#define GL_TEXTURE_SWIZZLE_RGBA 0x8E46
#endif
#ifndef GL_R8
#define GL_R8 0x8229
#endif
#ifndef GL_TEXTURE_MAX_ANISOTROPY_EXT
#define GL_TEXTURE_MAX_ANISOTROPY_EXT     0x84FE
#define GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT 0x84FF
#endif

#define TEX_MAX_LEVELS   15
#define TEX_SLICE_BYTES  (6 * 1024 * 1024)
#define TEX_WANT_ANISO   8.0f

struct _CmacsGnuseyeTex
{
  gint     ref;                 /* main thread only */
  guint    id;                  /* GL name, 0 = nothing yet */
  int      w, h;
  guint    serial;              /* a newer load outdates an older one */
  gchar   *path;                /* what was asked for last */
  CmacsGnuseyeTexChanged changed;
  gpointer changed_data;
};

/* One load, handed from the worker to Emacs's thread. */
typedef struct
{
  CmacsGnuseyeTex *tex;         /* a reference */
  guint    serial;
  gchar   *path;
  int      max_w;
  CmacsGnuseyeTexKind kind;
  /* The result: levels, one after the other. */
  guint8  *data;
  int      w, h, levels, bpp;
  gsize    off[TEX_MAX_LEVELS];
  /* Upload progress. */
  guint    id;
  int      level, row;
} TexLoad;

static GThreadPool *s_pool;
static gint s_loads;            /* loads not finished yet */

/* ── The texture object ─────────────────────────────────────────────── */

CmacsGnuseyeTex *
cmacs_gnuseye_tex_new (void)
{
  CmacsGnuseyeTex *t = g_new0 (CmacsGnuseyeTex, 1);
  t->ref = 1;
  return t;
}

CmacsGnuseyeTex *
cmacs_gnuseye_tex_ref (CmacsGnuseyeTex *t)
{
  if (t) t->ref++;
  return t;
}

void
cmacs_gnuseye_tex_unref (CmacsGnuseyeTex *t)
{
  if (!t || --t->ref > 0) return;
  if (t->id)
    {
      GLuint id = t->id;
      glDeleteTextures (1, &id);
    }
  g_free (t->path);
  g_free (t);
}

guint
cmacs_gnuseye_tex_id (CmacsGnuseyeTex *t)
{
  return t ? t->id : 0;
}

void
cmacs_gnuseye_tex_set_changed (CmacsGnuseyeTex *t, CmacsGnuseyeTexChanged fn,
                               gpointer data)
{
  if (!t) return;
  t->changed = fn;
  t->changed_data = data;
}

/* DATA is going away: T must not report to it any more.  (T may already
 * report to somebody else.) */
void
cmacs_gnuseye_tex_forget (CmacsGnuseyeTex *t, gpointer data)
{
  if (t && t->changed_data == data)
    cmacs_gnuseye_tex_set_changed (t, NULL, NULL);
}

const char *
cmacs_gnuseye_tex_path (CmacsGnuseyeTex *t)
{
  return t ? t->path : NULL;
}

/* Put T's current GL texture in map slot MAP of MODEL's material. */
void
cmacs_gnuseye_tex_bind_map (CmacsGnuseyeTex *t, GrlModel *model, int map)
{
  Model *m = model ? (Model *) grl_model_get_handle (model) : NULL;
  Texture2D gt = { 0 };

  if (!m || m->materialCount < 1 || !m->materials[0].maps) return;
  if (t && t->id)
    {
      gt.id = t->id;
      gt.width = t->w;
      gt.height = t->h;
      gt.mipmaps = 1;
      gt.format = PIXELFORMAT_UNCOMPRESSED_R8G8B8A8;
    }
  m->materials[0].maps[map].texture = gt;
}

/* ── GL ─────────────────────────────────────────────────────────────── */

static void
tex_params (int levels, CmacsGnuseyeTexKind kind)
{
  gboolean ring = (kind == CMACS_GNUSEYE_TEX_RING);

  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_WRAP_S,
                   ring ? GL_CLAMP_TO_EDGE : GL_REPEAT);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER,
                   levels > 1 ? GL_LINEAR_MIPMAP_LINEAR : GL_LINEAR);
  glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, levels - 1);
  if (levels > 1)
    {
      GLfloat most = 0.0f;
      /* Without the extension the query is an error and leaves 0. */
      glGetFloatv (GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT, &most);
      (void) glGetError ();
      if (most > 1.0f)
        glTexParameterf (GL_TEXTURE_2D, GL_TEXTURE_MAX_ANISOTROPY_EXT,
                         most < TEX_WANT_ANISO ? most : TEX_WANT_ANISO);
    }
  if (kind == CMACS_GNUSEYE_TEX_GRAY)
    {
      static const GLint sw[4] = { GL_RED, GL_RED, GL_RED, GL_ONE };
      glTexParameteriv (GL_TEXTURE_2D, GL_TEXTURE_SWIZZLE_RGBA, sw);
    }
}

void
cmacs_gnuseye_tex_upload_rgba (CmacsGnuseyeTex *t, const guint8 *px,
                               int w, int h)
{
  GLint prev = 0;

  if (!t || !px || w <= 0 || h <= 0) return;
  t->serial++;                  /* a load in flight lost */
  glGetIntegerv (GL_TEXTURE_BINDING_2D, &prev);
  glPixelStorei (GL_UNPACK_ALIGNMENT, 1);
  if (t->id && t->w == w && t->h == h)
    {
      glBindTexture (GL_TEXTURE_2D, t->id);
      glTexSubImage2D (GL_TEXTURE_2D, 0, 0, 0, w, h, GL_RGBA,
                       GL_UNSIGNED_BYTE, px);
      glBindTexture (GL_TEXTURE_2D, (GLuint) prev);
      return;
    }
  {
    GLuint id = 0, old = t->id;
    glGenTextures (1, &id);
    glBindTexture (GL_TEXTURE_2D, id);
    tex_params (1, CMACS_GNUSEYE_TEX_COLOR);
    glTexImage2D (GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA,
                  GL_UNSIGNED_BYTE, px);
    glBindTexture (GL_TEXTURE_2D, (GLuint) prev);
    if (old) glDeleteTextures (1, &old);
    t->id = id;
    t->w = w;
    t->h = h;
  }
  if (t->changed) t->changed (t, t->changed_data);
}

/* ── Worker side: decode, convert, mip chain ────────────────────────── */

/* How much of a pixel is open water, from its colour alone: clearly bluer
 * than it is red or green.  Ice and cloud are bright in all three, forest
 * is greener than blue.  Works for the flat blue of the Solar System
 * Scope map and for Blue Marble's near-black oceans. */
static guint8
water_of (guint8 r, guint8 g, guint8 b)
{
  int m = r > g ? r : g;
  int k;

  if (b < 10 || b <= m) return 0;
  k = (b - m) * 100 / b;                /* 0..100 */
  if (k <= 14) return 0;
  if (k >= 36) return 255;
  return (guint8) ((k - 14) * 255 / 22);
}

/* Halve level (SW x SH) into the next one: a box filter. */
static void
mip_down (const guint8 *src, int sw, int sh, guint8 *dst, int dw, int dh,
          int bpp)
{
  int x, y, c;

  for (y = 0; y < dh; y++)
    {
      int y0 = MIN (y * 2, sh - 1), y1 = MIN (y * 2 + 1, sh - 1);
      const guint8 *a = src + (gsize) y0 * sw * bpp;
      const guint8 *b = src + (gsize) y1 * sw * bpp;
      guint8 *d = dst + (gsize) y * dw * bpp;
      for (x = 0; x < dw; x++)
        {
          int x0 = MIN (x * 2, sw - 1) * bpp;
          int x1 = MIN (x * 2 + 1, sw - 1) * bpp;
          for (c = 0; c < bpp; c++)
            *d++ = (guint8) ((a[x0 + c] + a[x1 + c] + b[x0 + c]
                              + b[x1 + c] + 2) >> 2);
        }
    }
}

/* PB scaled so that it is at most MAX_W wide; consumes PB. */
static GdkPixbuf *
fit_width (GdkPixbuf *pb, int max_w)
{
  int w = gdk_pixbuf_get_width (pb), h = gdk_pixbuf_get_height (pb);

  if (max_w > 0 && w > max_w)
    {
      int nh = MAX (1, (int) ((gint64) h * max_w / w));
      GdkPixbuf *s = gdk_pixbuf_scale_simple (pb, max_w, nh,
                                              GDK_INTERP_BILINEAR);
      g_object_unref (pb);
      pb = s;
    }
  return pb;
}

static gboolean
load_decode (TexLoad *l)
{
  g_autoptr (GError) err = NULL;
  GdkPixbuf *pb = gdk_pixbuf_new_from_file (l->path, &err);
  int nc, rs, x, y, lw, lh, i;
  gsize total = 0;
  const guint8 *px;
  gboolean gray = (l->kind == CMACS_GNUSEYE_TEX_GRAY);

  if (!pb)
    {
      g_warning ("gnuseye: cannot decode %s: %s", l->path,
                 err ? err->message : "?");
      return FALSE;
    }
  pb = fit_width (pb, l->max_w);
  if (!pb) return FALSE;
  l->w = gdk_pixbuf_get_width (pb);
  l->h = gdk_pixbuf_get_height (pb);
  nc = gdk_pixbuf_get_n_channels (pb);
  rs = gdk_pixbuf_get_rowstride (pb);
  px = gdk_pixbuf_read_pixels (pb);
  l->bpp = gray ? 1 : 4;

  for (lw = l->w, lh = l->h, i = 0; i < TEX_MAX_LEVELS; i++)
    {
      l->off[i] = total;
      total += (gsize) lw * lh * l->bpp;
      l->levels = i + 1;
      if (lw == 1 && lh == 1) break;
      lw = MAX (1, lw / 2);
      lh = MAX (1, lh / 2);
    }
  l->data = g_try_malloc (total);
  if (!l->data)
    {
      g_object_unref (pb);
      return FALSE;
    }

  for (y = 0; y < l->h; y++)
    {
      const guint8 *s = px + (gsize) y * rs;
      guint8 *d = l->data + (gsize) y * l->w * l->bpp;
      for (x = 0; x < l->w; x++, s += nc)
        {
          if (gray)
            {
              *d++ = (guint8) ((s[0] * 77 + s[1] * 150 + s[2] * 29) >> 8);
              continue;
            }
          d[0] = s[0]; d[1] = s[1]; d[2] = s[2];
          d[3] = (l->kind == CMACS_GNUSEYE_TEX_EARTH)
                 ? water_of (s[0], s[1], s[2]) : (nc == 4 ? s[3] : 255);
          d += 4;
        }
    }
  g_object_unref (pb);

  for (lw = l->w, lh = l->h, i = 1; i < l->levels; i++)
    {
      int nw = MAX (1, lw / 2), nh = MAX (1, lh / 2);
      mip_down (l->data + l->off[i - 1], lw, lh, l->data + l->off[i],
                nw, nh, l->bpp);
      lw = nw;
      lh = nh;
    }
  return TRUE;
}

static void
load_free (TexLoad *l)
{
  if (l->id)
    {
      GLuint id = l->id;
      glDeleteTextures (1, &id);
    }
  cmacs_gnuseye_tex_unref (l->tex);
  g_free (l->path);
  g_free (l->data);
  g_free (l);
  s_loads--;
}

/* Upload the next slice; TRUE when the whole chain is in GL. */
static gboolean
load_upload_slice (TexLoad *l)
{
  GLenum fmt = l->bpp == 1 ? GL_RED : GL_RGBA;
  GLint prev = 0;
  gsize budget = TEX_SLICE_BYTES;

  glGetIntegerv (GL_TEXTURE_BINDING_2D, &prev);
  if (!l->id)
    {
      GLuint id = 0;
      int i;
      glGenTextures (1, &id);
      l->id = id;
      glBindTexture (GL_TEXTURE_2D, id);
      tex_params (l->levels, l->kind);
      for (i = 0; i < l->levels; i++)
        glTexImage2D (GL_TEXTURE_2D, i, l->bpp == 1 ? GL_R8 : GL_RGBA8,
                      MAX (1, l->w >> i), MAX (1, l->h >> i), 0, fmt,
                      GL_UNSIGNED_BYTE, NULL);
    }
  else
    glBindTexture (GL_TEXTURE_2D, l->id);

  glPixelStorei (GL_UNPACK_ALIGNMENT, 1);
  while (l->level < l->levels)
    {
      int lw = MAX (1, l->w >> l->level), lh = MAX (1, l->h >> l->level);
      gsize stride = (gsize) lw * l->bpp;
      int rows = (int) MIN ((gsize) (lh - l->row), budget / stride + 1);
      glTexSubImage2D (GL_TEXTURE_2D, l->level, 0, l->row, lw, rows, fmt,
                       GL_UNSIGNED_BYTE,
                       l->data + l->off[l->level] + (gsize) l->row * stride);
      l->row += rows;
      if (l->row >= lh) { l->level++; l->row = 0; }
      if ((gsize) rows * stride >= budget) break;
      budget -= (gsize) rows * stride;
    }
  glBindTexture (GL_TEXTURE_2D, (GLuint) prev);
  return l->level >= l->levels;
}

/* On Emacs's thread, once per slice. */
static gboolean
load_step (gpointer data)
{
  TexLoad *l = data;
  CmacsGnuseyeTex *t = l->tex;
  GLuint old;

  /* Nobody else holds the texture any more, a newer load replaced this
     one, or the file would not decode. */
  if (t->ref <= 1 || l->serial != t->serial || !l->data)
    {
      load_free (l);
      return G_SOURCE_REMOVE;
    }
  if (!load_upload_slice (l)) return G_SOURCE_CONTINUE;

  old = t->id;
  t->id = l->id;
  t->w = l->w;
  t->h = l->h;
  l->id = 0;
  if (old) glDeleteTextures (1, &old);
  if (t->changed) t->changed (t, t->changed_data);
  load_free (l);
  return G_SOURCE_REMOVE;
}

static void
load_worker (gpointer data, gpointer unused)
{
  TexLoad *l = data;

  (void) unused;
  if (!load_decode (l)) g_clear_pointer (&l->data, g_free);
  cmacs_glib_invoke_on_main (load_step, l, NULL);
}

gboolean
cmacs_gnuseye_tex_load (CmacsGnuseyeTex *t, const char *path, int max_w,
                        CmacsGnuseyeTexKind kind)
{
  TexLoad *l;
  int w = 0, h = 0;
  GLint most = 0;

  if (!t || !path || !*path) return FALSE;
  /* The header only: enough to tell an image from something else. */
  if (!gdk_pixbuf_get_file_info (path, &w, &h) || w <= 0 || h <= 0)
    return FALSE;
  glGetIntegerv (GL_MAX_TEXTURE_SIZE, &most);
  if (most > 0 && (max_w <= 0 || max_w > most)) max_w = most;

  g_free (t->path);
  t->path = g_strdup (path);
  l = g_new0 (TexLoad, 1);
  l->tex = cmacs_gnuseye_tex_ref (t);
  l->serial = ++t->serial;
  l->path = g_strdup (path);
  l->max_w = max_w;
  l->kind = kind;
  s_loads++;
  /* Two at a time: each holds a whole decoded map. */
  if (!s_pool)
    s_pool = g_thread_pool_new (load_worker, NULL, 2, FALSE, NULL);
  g_thread_pool_push (s_pool, l, NULL);
  return TRUE;
}

int
cmacs_gnuseye_tex_loads_pending (void)
{
  return s_loads;
}

/* ── Installing a downloaded map ────────────────────────────────────── */

/* Whether PATH ends as its format says it must.  libjpeg fills a cut-off
 * file with grey and calls it a warning, so decoding is not a test. */
static gboolean
image_is_whole (const char *path)
{
  g_autofree gchar *data = NULL;
  gsize len = 0, i;
  const guint8 *p;

  if (!g_file_get_contents (path, &data, &len, NULL) || len < 64)
    return FALSE;
  p = (const guint8 *) data;
  if (p[0] == 0xFF && p[1] == 0xD8)     /* JPEG: an EOI near the end */
    {
      for (i = len - 2; i + 64 > len; i--)
        if (p[i] == 0xFF && p[i + 1] == 0xD9) return TRUE;
      return FALSE;
    }
  if (memcmp (p, "\x89PNG", 4) == 0)
    return memcmp (p + len - 8, "IEND", 4) == 0;
  return TRUE;
}

/* Any thread.  SRC, checked and scaled to at most MAX_W wide, becomes DST
 * (JPEG or PNG by its name), which appears whole or not at all. */
gboolean
cmacs_gnuseye_install_image (const char *src, const char *dst, int max_w,
                             gchar **error_msg)
{
  g_autoptr (GError) err = NULL;
  g_autofree gchar *part = NULL;
  GdkPixbuf *pb;
  int w = 0, h = 0;
  gboolean ok, png = g_str_has_suffix (dst, ".png");

  if (!image_is_whole (src))
    {
      if (error_msg) *error_msg = g_strdup ("incomplete image");
      return FALSE;
    }
  part = g_strconcat (dst, ".part", NULL);
  pb = gdk_pixbuf_new_from_file (src, &err);
  if (pb)
    {
      w = gdk_pixbuf_get_width (pb);
      h = gdk_pixbuf_get_height (pb);
    }
  if (!pb || w < 2 || h < 1)
    ok = FALSE;
  else if (max_w > 0 && w > max_w)
    {
      pb = fit_width (pb, max_w);
      ok = pb && (png ? gdk_pixbuf_save (pb, part, "png", &err, NULL)
                      : gdk_pixbuf_save (pb, part, "jpeg", &err,
                                         "quality", "93", NULL));
    }
  else
    {
      /* The right size already: keep the bytes. */
      g_autoptr (GFile) a = g_file_new_for_path (src);
      g_autoptr (GFile) b = g_file_new_for_path (part);
      ok = g_file_copy (a, b, G_FILE_COPY_OVERWRITE, NULL, NULL, NULL, &err);
    }
  g_clear_object (&pb);
  if (ok && g_rename (part, dst) != 0)
    {
      ok = FALSE;
      g_set_error (&err, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                   "cannot rename %s", part);
    }
  if (!ok)
    {
      g_unlink (part);
      if (error_msg)
        *error_msg = g_strdup (err ? err->message : "cannot decode image");
    }
  return ok;
}

#endif /* HAVE_CMACS_GNUSEYE */
