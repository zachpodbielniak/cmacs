/* cmacs-imgedit-doc.c --- libregnum image-document bridge.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * The only imgedit TU that includes <libregnum.h>; wraps LrgImageDocument /
 * LrgImageLayer / LrgImageCanvas behind the plain-C cmacs-imgedit-doc.h API
 * so the DEFUN layer never sees raylib's `Color' typedef. */

#include <config.h>

#ifdef HAVE_CMACS_IMGEDIT

#include "cmacs-imgedit-doc.h"
#include "cmacs-media-save.h"
#include <libregnum.h>
#include <math.h>

struct CmacsImgeditDoc
{
  LrgImageDocument *doc;
  GrlImageBlendMode draw_blend;  /* blend mode for canvas drawing tools */
  GrlColor          draw_color;  /* current colour for the shape tools */
  gboolean          antialias;   /* rect/circle/ellipse via SDF coverage */
  guint8           *sel;         /* w*h selection mask (255=in), or NULL */
  int               sel_w, sel_h;
  GArray           *onion;       /* of IeOnionSave while onion skin is on */
  double            onion_prev, onion_next;
};

/* What a layer looked like before onion skin ghosted it. */
typedef struct
{
  LrgImageLayer *layer;         /* ref */
  gboolean       visible;
  gfloat         opacity;
} IeOnionSave;

static void
ie_onion_save_clear (gpointer data)
{
  g_clear_object (&((IeOnionSave *) data)->layer);
}

/* Give every layer its own visibility and opacity back. */
static void
ie_onion_lift (CmacsImgeditDoc *d)
{
  guint i;

  if (d->onion == NULL)
    return;
  for (i = 0; i < d->onion->len; i++)
    {
      IeOnionSave *save = &g_array_index (d->onion, IeOnionSave, i);

      lrg_image_layer_set_visible (save->layer, save->visible);
      lrg_image_layer_set_opacity (save->layer, save->opacity);
    }
  g_clear_pointer (&d->onion, g_array_unref);
  lrg_image_document_mark_dirty (d->doc);
}

/* Ghost the neighbours of the active layer, remembering how every layer
   was.  Onion skin must not be on already.  */
static void
ie_onion_lay (CmacsImgeditDoc *d)
{
  guint n = lrg_image_document_get_n_layers (d->doc);
  guint active = lrg_image_document_get_active_index (d->doc);
  guint i;

  d->onion = g_array_sized_new (FALSE, FALSE, sizeof (IeOnionSave), n);
  g_array_set_clear_func (d->onion, ie_onion_save_clear);
  for (i = 0; i < n; i++)
    {
      LrgImageLayer *l = lrg_image_document_get_layer (d->doc, i);
      gboolean is_prev = active > 0 && i == active - 1;
      gboolean is_next = i == active + 1;
      IeOnionSave save;

      save.layer = g_object_ref (l);
      save.visible = lrg_image_layer_get_visible (l);
      save.opacity = lrg_image_layer_get_opacity (l);
      g_array_append_val (d->onion, save);
      lrg_image_layer_set_visible (l, i == active || is_prev || is_next);
      lrg_image_layer_set_opacity (l, i == active ? 1.0f
                                      : is_prev ? (gfloat) d->onion_prev
                                      : (gfloat) d->onion_next);
    }
  lrg_image_document_mark_dirty (d->doc);
}

/* Take onion skin off for the work of a reader that wants the picture and
   not what the screen shows; TRUE when it was on and must be laid again. */
static gboolean
ie_onion_suspend (CmacsImgeditDoc *d)
{
  gboolean on = d->onion != NULL;

  ie_onion_lift (d);
  return on;
}

static void
ie_onion_resume (CmacsImgeditDoc *d, gboolean on)
{
  if (on)
    ie_onion_lay (d);
}

/* raylib does not check its allocations, so a canvas that cannot be had is
   a crash and not an error: refuse it first. */
gboolean
cmacs_imgedit_size_ok (gint64 w, gint64 h)
{
  return w > 0 && h > 0
         && w <= CMACS_IMGEDIT_MAX_PIXELS && h <= CMACS_IMGEDIT_MAX_PIXELS
         && w * h <= CMACS_IMGEDIT_MAX_PIXELS;
}

CmacsImgeditDoc *
cmacs_imgedit_doc_new (int w, int h)
{
  CmacsImgeditDoc *d;

  if (!cmacs_imgedit_size_ok (w, h))
    return NULL;
  d = g_new0 (CmacsImgeditDoc, 1);
  d->doc = lrg_image_document_new (w, h);
  d->draw_blend = GRL_IMAGE_BLEND_OVER;
  d->draw_color.r = 0; d->draw_color.g = 0; d->draw_color.b = 0;
  d->draw_color.a = 255;
  return d;
}

CmacsImgeditDoc *
cmacs_imgedit_doc_new_from_file (const char *path, char **error_msg)
{
  CmacsImgeditDoc *d;
  GrlImage *img;

  img = grl_image_new_from_file (path);
  if (img == NULL || grl_image_get_width (img) <= 0)
    {
      if (error_msg)
        *error_msg = g_strdup_printf ("could not load image '%s'", path);
      g_clear_object (&img);
      return NULL;
    }
  d = g_new0 (CmacsImgeditDoc, 1);
  d->doc = lrg_image_document_new_from_image (img);
  d->draw_blend = GRL_IMAGE_BLEND_OVER;
  d->draw_color.r = 0; d->draw_color.g = 0; d->draw_color.b = 0;
  d->draw_color.a = 255;
  g_object_unref (img);
  return d;
}

void
cmacs_imgedit_doc_free (CmacsImgeditDoc *d)
{
  if (d == NULL)
    return;
  g_clear_pointer (&d->onion, g_array_unref);
  g_clear_object (&d->doc);
  g_clear_pointer (&d->sel, g_free);
  g_free (d);
}

int
cmacs_imgedit_doc_width (CmacsImgeditDoc *d)
{
  return d ? lrg_image_document_get_width (d->doc) : 0;
}

int
cmacs_imgedit_doc_height (CmacsImgeditDoc *d)
{
  return d ? lrg_image_document_get_height (d->doc) : 0;
}

guint
cmacs_imgedit_doc_n_layers (CmacsImgeditDoc *d)
{
  return d ? lrg_image_document_get_n_layers (d->doc) : 0;
}

guint
cmacs_imgedit_doc_add_layer (CmacsImgeditDoc *d, const char *name)
{
  return d ? lrg_image_document_add_layer (d->doc, name) : 0;
}

gint
cmacs_imgedit_doc_add_layer_from_file (CmacsImgeditDoc *d, const char *path,
                                       const char *name, char **error_msg)
{
  GrlImage *img;
  guint idx;

  if (d == NULL)
    return -1;
  img = grl_image_new_from_file (path);
  if (img == NULL || grl_image_get_width (img) <= 0)
    {
      if (error_msg)
        *error_msg = g_strdup_printf ("could not load image '%s'", path);
      g_clear_object (&img);
      return -1;
    }
  idx = lrg_image_document_add_layer_for_image (d->doc, img, name);
  g_object_unref (img);
  return (gint) idx;
}

gint
cmacs_imgedit_doc_add_layer_rgba (CmacsImgeditDoc *d, int w, int h,
                                  const guint8 *rgba, gsize n,
                                  const char *name)
{
  GrlImage *img;
  guint idx;

  if (d == NULL || rgba == NULL || w <= 0 || h <= 0)
    return -1;
  if (n < (gsize) w * h * 4)
    return -1;
  img = grl_image_new_from_pixels (w, h,
                                   GRL_PIXELFORMAT_UNCOMPRESSED_R8G8B8A8, rgba);
  if (img == NULL)
    return -1;
  idx = lrg_image_document_add_layer_for_image (d->doc, img, name);
  g_object_unref (img);
  return (gint) idx;
}

gboolean
cmacs_imgedit_doc_remove_layer (CmacsImgeditDoc *d, guint idx)
{
  return d ? lrg_image_document_remove_layer (d->doc, idx) : FALSE;
}

gboolean
cmacs_imgedit_doc_move_layer (CmacsImgeditDoc *d, guint from, guint to)
{
  return d ? lrg_image_document_move_layer (d->doc, from, to) : FALSE;
}

gint
cmacs_imgedit_doc_duplicate_layer (CmacsImgeditDoc *d, guint idx)
{
  return d ? lrg_image_document_duplicate_layer (d->doc, idx) : -1;
}

guint
cmacs_imgedit_doc_active (CmacsImgeditDoc *d)
{
  return d ? lrg_image_document_get_active_index (d->doc) : 0;
}

void
cmacs_imgedit_doc_set_active (CmacsImgeditDoc *d, guint idx)
{
  if (d == NULL || idx == lrg_image_document_get_active_index (d->doc))
    return;
  /* onion skin follows the frame being drawn */
  if (d->onion != NULL)
    {
      ie_onion_lift (d);
      lrg_image_document_set_active_index (d->doc, idx);
      ie_onion_lay (d);
    }
  else
    lrg_image_document_set_active_index (d->doc, idx);
}

static LrgImageLayer *
layer_at (CmacsImgeditDoc *d, guint idx)
{
  return d ? lrg_image_document_get_layer (d->doc, idx) : NULL;
}

const char *
cmacs_imgedit_doc_layer_name (CmacsImgeditDoc *d, guint idx)
{
  LrgImageLayer *l = layer_at (d, idx);
  return l ? lrg_image_layer_get_name (l) : NULL;
}

void
cmacs_imgedit_doc_set_layer_name (CmacsImgeditDoc *d, guint idx,
                                  const char *name)
{
  LrgImageLayer *l = layer_at (d, idx);
  if (l)
    lrg_image_layer_set_name (l, name);
}

double
cmacs_imgedit_doc_layer_opacity (CmacsImgeditDoc *d, guint idx)
{
  LrgImageLayer *l = layer_at (d, idx);
  return l ? lrg_image_layer_get_opacity (l) : 1.0;
}

void
cmacs_imgedit_doc_set_layer_opacity (CmacsImgeditDoc *d, guint idx, double o)
{
  LrgImageLayer *l = layer_at (d, idx);
  if (l)
    {
      lrg_image_layer_set_opacity (l, (gfloat) o);
      lrg_image_document_mark_dirty (d->doc);
    }
}

gint
cmacs_imgedit_doc_layer_blend (CmacsImgeditDoc *d, guint idx)
{
  LrgImageLayer *l = layer_at (d, idx);
  return l ? (gint) lrg_image_layer_get_blend_mode (l) : 0;
}

void
cmacs_imgedit_doc_set_layer_blend (CmacsImgeditDoc *d, guint idx, gint mode)
{
  LrgImageLayer *l = layer_at (d, idx);
  if (l)
    {
      lrg_image_layer_set_blend_mode (l, (GrlImageBlendMode) mode);
      lrg_image_document_mark_dirty (d->doc);
    }
}

gboolean
cmacs_imgedit_doc_layer_visible (CmacsImgeditDoc *d, guint idx)
{
  LrgImageLayer *l = layer_at (d, idx);
  return l ? lrg_image_layer_get_visible (l) : FALSE;
}

void
cmacs_imgedit_doc_set_layer_visible (CmacsImgeditDoc *d, guint idx, gboolean v)
{
  LrgImageLayer *l = layer_at (d, idx);
  if (l)
    {
      lrg_image_layer_set_visible (l, v);
      lrg_image_document_mark_dirty (d->doc);
    }
}

gboolean
cmacs_imgedit_doc_layer_locked (CmacsImgeditDoc *d, guint idx)
{
  LrgImageLayer *l = layer_at (d, idx);
  return l && lrg_image_layer_get_locked (l);
}

void
cmacs_imgedit_doc_set_layer_locked (CmacsImgeditDoc *d, guint idx, gboolean v)
{
  LrgImageLayer *l = layer_at (d, idx);
  if (l)
    lrg_image_layer_set_locked (l, v);
}

void
cmacs_imgedit_doc_layer_offset (CmacsImgeditDoc *d, guint idx, int *x, int *y)
{
  LrgImageLayer *l = layer_at (d, idx);
  if (l)
    lrg_image_layer_get_offset (l, x, y);
}

void
cmacs_imgedit_doc_set_layer_offset (CmacsImgeditDoc *d, guint idx, int x, int y)
{
  LrgImageLayer *l = layer_at (d, idx);
  if (l)
    {
      lrg_image_layer_set_offset (l, x, y);
      lrg_image_document_mark_dirty (d->doc);
    }
}

/* The active layer's backing image, or NULL if none / locked. */
static GrlImage *
editable_image (CmacsImgeditDoc *d)
{
  LrgImageLayer *l;

  if (d == NULL)
    return NULL;
  l = lrg_image_document_get_active_layer (d->doc);
  if (l == NULL || lrg_image_layer_get_locked (l))
    return NULL;
  return lrg_image_layer_get_image (l);
}

void
cmacs_imgedit_doc_set_draw_blend (CmacsImgeditDoc *d, gint mode)
{
  if (d)
    d->draw_blend = (GrlImageBlendMode) mode;
}

void
cmacs_imgedit_doc_fill (CmacsImgeditDoc *d,
                        guint8 r, guint8 g, guint8 b, guint8 a)
{
  GrlImage *img = editable_image (d);
  GrlColor col;

  if (img == NULL)
    return;
  col.r = r; col.g = g; col.b = b; col.a = a;
  grl_image_clear_background (img, &col);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_set_pixel (CmacsImgeditDoc *d, int x, int y,
                             guint8 r, guint8 g, guint8 b, guint8 a)
{
  GrlImage *img = editable_image (d);
  GrlColor col;

  if (img == NULL)
    return;
  col.r = r; col.g = g; col.b = b; col.a = a;
  grl_image_draw_pixel (img, x, y, &col);
  lrg_image_document_mark_dirty (d->doc);
}

/* ── Anti-aliased shapes (signed distance fields, libregnum 0.14) ───────
 * One closure describes every shape: a box, a rounded box, a circle or an
 * ellipse centred on (CX, CY) in image pixel space, optionally hollowed
 * into a stroke of width STROKE straddling the outline (|d| - stroke/2).
 * lrg_image_canvas_fill_sdf_rect() turns the distance into one-pixel
 * coverage ramps; the pixels go through the tool blend mode, so with the
 * default OVER the soft edge composites over what is already there. */
enum { IE_SDF_BOX = 0, IE_SDF_ROUND_BOX, IE_SDF_CIRCLE, IE_SDF_ELLIPSE };

typedef struct
{
  int    kind;
  gfloat cx, cy;      /* centre */
  gfloat ab[2];       /* half extents / radii */
  gfloat radius;      /* corner radius (round box) */
  gfloat stroke;      /* 0 = filled */
} IeSdfShape;

static gfloat
ie_sdf_eval (const gfloat p[2], gpointer user_data)
{
  const IeSdfShape *s = user_data;
  gfloat q[2];
  gfloat dist;

  q[0] = p[0] - s->cx;
  q[1] = p[1] - s->cy;
  switch (s->kind)
    {
    case IE_SDF_ROUND_BOX:
      dist = lrg_sdf2_round_box (q, s->ab, s->radius);
      break;
    case IE_SDF_CIRCLE:
      dist = lrg_sdf2_circle (q, s->ab[0]);
      break;
    case IE_SDF_ELLIPSE:
      dist = lrg_sdf2_ellipse (q, s->ab);
      break;
    default:
      dist = lrg_sdf2_box (q, s->ab);
      break;
    }
  /* A stroke is the band of half its width either side of the outline. */
  if (s->stroke > 0.0f)
    dist = fabsf (dist) - s->stroke * 0.5f;
  return dist;
}

/* Rasterise one SDF shape onto IMG in the current colour and tool blend. */
static void
ie_sdf_draw (CmacsImgeditDoc *d, GrlImage *img, int kind, double cx,
             double cy, double ax, double ay, double radius, int stroke)
{
  g_autoptr (LrgImageCanvas) c = NULL;
  IeSdfShape shape;
  double grow;
  int x0, y0, x1, y1;

  shape.kind = kind;
  shape.cx = (gfloat) cx;
  shape.cy = (gfloat) cy;
  shape.ab[0] = (gfloat) ax;
  shape.ab[1] = (gfloat) ay;
  shape.radius = (gfloat) radius;
  shape.stroke = (gfloat) (stroke > 0 ? stroke : 0);

  /* Visit only the bounding box, grown by half the stroke plus the
     one-pixel coverage ramp, so a small shape on a big canvas is cheap. */
  grow = (double) shape.stroke * 0.5 + 2.0;
  x0 = (int) floor (cx - ax - grow);
  y0 = (int) floor (cy - ay - grow);
  x1 = (int) ceil (cx + ax + grow);
  y1 = (int) ceil (cy + ay + grow);

  c = lrg_image_canvas_new_for_image (img);
  lrg_image_canvas_set_blend_mode (c, d->draw_blend);
  lrg_image_canvas_fill_sdf_rect (c, x0, y0, x1 - x0, y1 - y0, ie_sdf_eval,
                                  &shape, &d->draw_color);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_set_antialias (CmacsImgeditDoc *d, gboolean on)
{
  if (d)
    d->antialias = on;
}

gboolean
cmacs_imgedit_doc_antialias (CmacsImgeditDoc *d)
{
  return d ? d->antialias : FALSE;
}

void
cmacs_imgedit_doc_draw_rounded_rect (CmacsImgeditDoc *d, int x, int y,
                                     int w, int h, int radius,
                                     gboolean filled, int thickness)
{
  GrlImage *img = editable_image (d);

  if (img == NULL || w <= 0 || h <= 0)
    return;
  /* Rounded corners only exist as a distance field: always anti-aliased. */
  ie_sdf_draw (d, img, IE_SDF_ROUND_BOX, x + w * 0.5, y + h * 0.5, w * 0.5,
               h * 0.5, MAX (0, radius), filled ? 0 : MAX (1, thickness));
}

void
cmacs_imgedit_doc_set_color (CmacsImgeditDoc *d,
                             guint8 r, guint8 g, guint8 b, guint8 a)
{
  if (d == NULL)
    return;
  d->draw_color.r = r;
  d->draw_color.g = g;
  d->draw_color.b = b;
  d->draw_color.a = a;
}

void
cmacs_imgedit_doc_draw_line (CmacsImgeditDoc *d, int x1, int y1, int x2, int y2,
                             int thickness)
{
  GrlImage *img = editable_image (d);
  g_autoptr (LrgImageCanvas) c = NULL;
  int t;

  if (img == NULL)
    return;
  t = MAX (1, thickness);
  c = lrg_image_canvas_new_for_image (img);
  lrg_image_canvas_set_blend_mode (c, d->draw_blend);
  lrg_image_canvas_draw_line (c, x1, y1, x2, y2, t, &d->draw_color);
  /* raylib's thick-line rasterizer can leave the very endpoints
     unpainted; cap both ends so a stroke reaches exactly where the
     user pressed and released (pixel-art fidelity, smooth brush
     segment joins).  */
  if (t <= 1)
    {
      lrg_image_canvas_fill_rect (c, x1, y1, 1, 1, &d->draw_color);
      lrg_image_canvas_fill_rect (c, x2, y2, 1, 1, &d->draw_color);
    }
  else
    {
      lrg_image_canvas_fill_circle (c, x1, y1, t / 2, &d->draw_color);
      lrg_image_canvas_fill_circle (c, x2, y2, t / 2, &d->draw_color);
    }
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_draw_rect (CmacsImgeditDoc *d, int x, int y, int w, int h,
                             gboolean filled, int thickness)
{
  GrlImage *img = editable_image (d);
  g_autoptr (LrgImageCanvas) c = NULL;

  if (img == NULL)
    return;
  if (d->antialias)
    {
      /* Same outline as the aliased path: the box spans [x, x+w] and a
         stroke straddles that edge. */
      ie_sdf_draw (d, img, IE_SDF_BOX, x + w * 0.5, y + h * 0.5,
                   ABS (w) * 0.5, ABS (h) * 0.5, 0.0,
                   filled ? 0 : MAX (1, thickness));
      return;
    }
  c = lrg_image_canvas_new_for_image (img);
  lrg_image_canvas_set_blend_mode (c, d->draw_blend);
  if (filled)
    {
      lrg_image_canvas_fill_rect (c, x, y, w, h, &d->draw_color);
    }
  else
    {
      int t = MAX (1, thickness);
      lrg_image_canvas_draw_line (c, x, y, x + w, y, t, &d->draw_color);
      lrg_image_canvas_draw_line (c, x + w, y, x + w, y + h, t, &d->draw_color);
      lrg_image_canvas_draw_line (c, x + w, y + h, x, y + h, t, &d->draw_color);
      lrg_image_canvas_draw_line (c, x, y + h, x, y, t, &d->draw_color);
    }
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_draw_circle (CmacsImgeditDoc *d, int cx, int cy, int radius,
                               gboolean filled, int thickness)
{
  GrlImage *img = editable_image (d);
  g_autoptr (LrgImageCanvas) c = NULL;

  if (img == NULL)
    return;
  if (d->antialias)
    {
      /* Centred on the middle of pixel (CX, CY), like the raster disc. */
      ie_sdf_draw (d, img, IE_SDF_CIRCLE, cx + 0.5, cy + 0.5, radius, radius,
                   0.0, filled ? 0 : MAX (1, thickness));
      return;
    }
  c = lrg_image_canvas_new_for_image (img);
  lrg_image_canvas_set_blend_mode (c, d->draw_blend);
  if (filled)
    lrg_image_canvas_fill_circle (c, cx, cy, radius, &d->draw_color);
  else
    lrg_image_canvas_stroke_circle (c, cx, cy, radius, MAX (1, thickness),
                                    &d->draw_color);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_draw_arrow (CmacsImgeditDoc *d, int x1, int y1,
                              int x2, int y2, int thickness)
{
  GrlImage *img = editable_image (d);
  g_autoptr (LrgImageCanvas) c = NULL;
  double dx, dy, len, ux, uy, px, py, head, cross;
  GrlVector2 tip, b1, b2, tmp;

  if (img == NULL)
    return;
  dx = x2 - x1;
  dy = y2 - y1;
  len = sqrt (dx * dx + dy * dy);
  if (len < 1.0)
    return;
  ux = dx / len;
  uy = dy / len;
  px = -uy;                     /* perpendicular unit vector */
  py = ux;
  head = MAX (6.0, 3.0 * MAX (1, thickness));
  head = MIN (head, len);

  c = lrg_image_canvas_new_for_image (img);
  lrg_image_canvas_set_blend_mode (c, d->draw_blend);
  /* Shaft stops where the head begins so a thick line never pokes out. */
  lrg_image_canvas_draw_line (c, x1, y1,
                              (int) (x2 - ux * head), (int) (y2 - uy * head),
                              MAX (1, thickness), &d->draw_color);

  tip.x = (gfloat) x2;
  tip.y = (gfloat) y2;
  b1.x = (gfloat) (x2 - ux * head + px * head * 0.5);
  b1.y = (gfloat) (y2 - uy * head + py * head * 0.5);
  b2.x = (gfloat) (x2 - ux * head - px * head * 0.5);
  b2.y = (gfloat) (y2 - uy * head - py * head * 0.5);
  /* raylib fills triangles for one winding only; normalise the vertex
     order so the head shows for every drag direction. */
  cross = ((double) b1.x - tip.x) * ((double) b2.y - tip.y)
        - ((double) b1.y - tip.y) * ((double) b2.x - tip.x);
  if (cross < 0.0)
    {
      tmp = b1;
      b1 = b2;
      b2 = tmp;
    }
  grl_image_draw_triangle (img, &tip, &b1, &b2, &d->draw_color);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_draw_ellipse (CmacsImgeditDoc *d, int cx, int cy,
                                int rx, int ry, gboolean filled, int thickness)
{
  GrlImage *img = editable_image (d);
  GrlImageBlendMode prev;

  if (img == NULL || rx <= 0 || ry <= 0)
    return;
  if (d->antialias)
    {
      ie_sdf_draw (d, img, IE_SDF_ELLIPSE, cx + 0.5, cy + 0.5, rx, ry, 0.0,
                   filled ? 0 : MAX (1, thickness));
      return;
    }
  /* These draw on the raw image (no canvas), so apply the tool blend
     mode there for consistency with the canvas-based shapes. */
  prev = grl_image_get_blend_mode (img);
  grl_image_set_blend_mode (img, d->draw_blend);
  if (filled)
    grl_image_draw_ellipse (img, cx, cy, rx, ry, &d->draw_color);
  else
    grl_image_draw_ellipse_lines (img, cx, cy, rx, ry, MAX (1, thickness),
                                  &d->draw_color);
  grl_image_set_blend_mode (img, prev);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_draw_text (CmacsImgeditDoc *d, int x, int y,
                             const char *text, int size)
{
  GrlImage *img = editable_image (d);
  GrlImageBlendMode prev;

  if (img == NULL || text == NULL || *text == '\0')
    return;
  prev = grl_image_get_blend_mode (img);
  grl_image_set_blend_mode (img, d->draw_blend);
  /* Falls back to the embedded bitmap font when no window exists, so
     this is safe headless. */
  grl_image_draw_text (img, text, x, y, MAX (4, size), &d->draw_color);
  grl_image_set_blend_mode (img, prev);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_flood_fill (CmacsImgeditDoc *d, int x, int y,
                              guint8 r, guint8 g, guint8 b, guint8 a,
                              int tolerance)
{
  GrlImage *img = editable_image (d);
  GrlColor col;

  if (img == NULL)
    return;
  col.r = r; col.g = g; col.b = b; col.a = a;
  grl_image_flood_fill (img, x, y, &col, tolerance);
  lrg_image_document_mark_dirty (d->doc);
}

/* ── Whole-document transforms (all layers) ────────────────────────────
 * Flip is a document-level, dimension-preserving transform, so it applies to
 * every layer (including locked ones); adjustments/filters below apply only to
 * the active layer, matching how raster editors scope "apply filter".
 *
 * A layer need not have the size of the canvas: a pasted picture is as big
 * as it is and sits at an offset.  Every transform here moves the layer's
 * rectangle as well as its pixels. */
void
cmacs_imgedit_doc_flip (CmacsImgeditDoc *d, gboolean horizontal)
{
  int w, h;
  guint i, n;

  if (d == NULL)
    return;
  w = lrg_image_document_get_width (d->doc);
  h = lrg_image_document_get_height (d->doc);
  n = lrg_image_document_get_n_layers (d->doc);
  for (i = 0; i < n; i++)
    {
      LrgImageLayer *l = lrg_image_document_get_layer (d->doc, i);
      GrlImage *img = l ? lrg_image_layer_get_image (l) : NULL;
      int ox = 0, oy = 0;

      if (img == NULL)
        continue;
      lrg_image_layer_get_offset (l, &ox, &oy);
      if (horizontal)
        {
          grl_image_flip_horizontal (img);
          ox = w - ox - grl_image_get_width (img);
        }
      else
        {
          grl_image_flip_vertical (img);
          oy = h - oy - grl_image_get_height (img);
        }
      lrg_image_layer_set_offset (l, ox, oy);
    }
  lrg_image_document_mark_dirty (d->doc);
}

/* ── Active-layer colour adjustments ───────────────────────────────────── */
void
cmacs_imgedit_doc_brightness (CmacsImgeditDoc *d, int amount)
{
  GrlImage *img = editable_image (d);
  if (img == NULL) return;
  grl_image_color_brightness (img, amount);      /* -255..255 */
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_contrast (CmacsImgeditDoc *d, double amount)
{
  GrlImage *img = editable_image (d);
  if (img == NULL) return;
  grl_image_color_contrast (img, (gfloat) amount); /* -100..100 */
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_invert (CmacsImgeditDoc *d)
{
  GrlImage *img = editable_image (d);
  if (img == NULL) return;
  grl_image_color_invert (img);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_grayscale (CmacsImgeditDoc *d)
{
  GrlImage *img = editable_image (d);
  if (img == NULL) return;
  grl_image_color_grayscale (img);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_tint (CmacsImgeditDoc *d,
                        guint8 r, guint8 g, guint8 b, guint8 a)
{
  GrlImage *img = editable_image (d);
  GrlColor col;
  if (img == NULL) return;
  col.r = r; col.g = g; col.b = b; col.a = a;
  grl_image_color_tint (img, &col);              /* multiply by tint */
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_color_replace (CmacsImgeditDoc *d,
                                 guint8 fr, guint8 fg, guint8 fb, guint8 fa,
                                 guint8 tr, guint8 tg, guint8 tb, guint8 ta)
{
  GrlImage *img = editable_image (d);
  GrlColor from, to;
  if (img == NULL) return;
  from.r = fr; from.g = fg; from.b = fb; from.a = fa;
  to.r = tr; to.g = tg; to.b = tb; to.a = ta;
  grl_image_color_replace (img, &from, &to);     /* exact-match swap */
  lrg_image_document_mark_dirty (d->doc);
}

/* ── Whole-document geometric transforms ─────────────────────────────────
 * The document's own resize, crop and rotate treat every layer as a full
 * canvas.  They are still what changes the canvas size; the layers get
 * pictures and offsets of their own. */

/* One layer after a transform; a NULL image is a layer without one. */
typedef struct
{
  GrlImage *img;                /* owned */
  int       x, y;               /* its offset */
} IeLayerNew;

static void
ie_layer_new_clear (gpointer data)
{
  g_clear_object (&((IeLayerNew *) data)->img);
}

static GArray *
ie_layers_new (guint n)
{
  GArray *a = g_array_sized_new (FALSE, TRUE, sizeof (IeLayerNew), n);

  g_array_set_clear_func (a, ie_layer_new_clear);
  g_array_set_size (a, n);
  return a;
}

/* Make the canvas W x H and give every layer what NEW (freed) holds. */
static void
ie_layers_install (CmacsImgeditDoc *d, int w, int h, GArray *new)
{
  guint i;

  lrg_image_document_resize (d->doc, w, h, TRUE);
  for (i = 0; i < new->len; i++)
    {
      IeLayerNew *k = &g_array_index (new, IeLayerNew, i);
      LrgImageLayer *l = lrg_image_document_get_layer (d->doc, i);

      if (l == NULL || k->img == NULL)
        continue;
      lrg_image_layer_set_image (l, k->img);
      lrg_image_layer_set_offset (l, k->x, k->y);
    }
  g_array_unref (new);
  lrg_image_document_mark_dirty (d->doc);
}

/* Whether D can have a canvas of W x H.  Each of its layers is that big for
   a moment on the way (see ie_layers_install), so many of them may together
   take at most four times what one may, unless they did before. */
static gboolean
ie_canvas_ok (CmacsImgeditDoc *d, int w, int h)
{
  gint64 n = lrg_image_document_get_n_layers (d->doc);

  return cmacs_imgedit_size_ok (w, h)
         && (n * w * h <= 4 * CMACS_IMGEDIT_MAX_PIXELS
             || (gint64) w * h
                <= (gint64) lrg_image_document_get_width (d->doc)
                   * lrg_image_document_get_height (d->doc));
}

/* Where the span [POS, POS + LEN) of a canvas FROM long lies when the canvas
   is TO long.  The edges are what is rounded, so spans that touch still do
   and one that is the whole canvas stays that. */
static void
ie_scale_span (int pos, int len, int from, int to, gint64 *out_pos,
               gint64 *out_len)
{
  double k = (double) to / from;
  double a = floor (pos * k + 0.5);
  double b = floor (((double) pos + len) * k + 0.5);

  *out_pos = (gint64) CLAMP (a, G_MININT, G_MAXINT);
  *out_len = MAX (1, (gint64) (b - a));
}

/* Resize the canvas to W x H, and every layer with it.  FILTER is -2
   nearest, -1 bilinear, or a filter of cmacs_imgedit_doc_resize_filtered. */
static gboolean
ie_resize (CmacsImgeditDoc *d, int w, int h, int filter)
{
  GArray *new;
  int cw, ch;
  guint i, n;

  if (d == NULL || !ie_canvas_ok (d, w, h))
    return FALSE;
  cw = lrg_image_document_get_width (d->doc);
  ch = lrg_image_document_get_height (d->doc);
  n = lrg_image_document_get_n_layers (d->doc);

  /* 1. Nothing is touched unless every layer can be had. */
  for (i = 0; i < n; i++)
    {
      LrgImageLayer *l = lrg_image_document_get_layer (d->doc, i);
      GrlImage *src = l ? lrg_image_layer_get_image (l) : NULL;
      int ox = 0, oy = 0;
      gint64 x, y, lw, lh;

      if (src == NULL)
        continue;
      lrg_image_layer_get_offset (l, &ox, &oy);
      ie_scale_span (ox, grl_image_get_width (src), cw, w, &x, &lw);
      ie_scale_span (oy, grl_image_get_height (src), ch, h, &y, &lh);
      if (!cmacs_imgedit_size_ok (lw, lh))
        return FALSE;
    }

  /* 2. Resample every layer from its own pixels. */
  new = ie_layers_new (n);
  for (i = 0; i < n; i++)
    {
      LrgImageLayer *l = lrg_image_document_get_layer (d->doc, i);
      GrlImage *src = l ? lrg_image_layer_get_image (l) : NULL;
      IeLayerNew *k = &g_array_index (new, IeLayerNew, i);
      GrlImage *out = NULL;
      int ox = 0, oy = 0;
      gint64 x, y, lw, lh;

      if (src == NULL)
        continue;
      lrg_image_layer_get_offset (l, &ox, &oy);
      ie_scale_span (ox, grl_image_get_width (src), cw, w, &x, &lw);
      ie_scale_span (oy, grl_image_get_height (src), ch, h, &y, &lh);
      if (filter >= 0)
        {
          static const LrgResampleFilter filters[]
            = { LRG_RESAMPLE_FILTER_BOX, LRG_RESAMPLE_FILTER_MITCHELL,
                LRG_RESAMPLE_FILTER_LANCZOS3 };
          int factor = MIN (grl_image_get_width (src) / (int) lw,
                            grl_image_get_height (src) / (int) lh);

          factor = CLAMP (factor, 1, LRG_IMAGE_DOWNSAMPLE_MAX_FACTOR);
          if (factor >= 2)
            out = lrg_image_downsample (src, (guint) factor,
                                        filters[MIN (filter, 2)]);
        }
      if (out == NULL)
        out = grl_image_copy (src);
      if (grl_image_get_width (out) != lw || grl_image_get_height (out) != lh)
        {
          if (filter == -2)
            grl_image_resize_nearest (out, (int) lw, (int) lh);
          else
            grl_image_resize (out, (int) lw, (int) lh);
        }
      k->img = out;
      k->x = (int) x;
      k->y = (int) y;
    }
  ie_layers_install (d, w, h, new);
  return TRUE;
}

gboolean
cmacs_imgedit_doc_resize (CmacsImgeditDoc *d, int w, int h, gboolean nearest)
{
  return ie_resize (d, w, h, nearest ? -2 : -1);
}

/* Crop the canvas to the rectangle X Y W H (which may reach past it).  A
   layer that filled the old canvas fills the new one, as the drawing tools
   expect; any other keeps the part of it that is inside, where it was. */
gboolean
cmacs_imgedit_doc_crop (CmacsImgeditDoc *d, int x, int y, int w, int h)
{
  GrlColor clear = { 0, 0, 0, 0 };
  GArray *new;
  int cw, ch;
  guint i, n;

  if (d == NULL || !ie_canvas_ok (d, w, h))
    return FALSE;
  cw = lrg_image_document_get_width (d->doc);
  ch = lrg_image_document_get_height (d->doc);
  n = lrg_image_document_get_n_layers (d->doc);
  new = ie_layers_new (n);
  for (i = 0; i < n; i++)
    {
      LrgImageLayer *l = lrg_image_document_get_layer (d->doc, i);
      GrlImage *src = l ? lrg_image_layer_get_image (l) : NULL;
      IeLayerNew *k = &g_array_index (new, IeLayerNew, i);
      int ox = 0, oy = 0, lw, lh;
      gint64 x0, y0, x1, y1;            /* what is kept, on the old canvas */
      gint64 fx, fy;                    /* where the new picture starts */
      gint64 row;
      gboolean fills, any;
      const guint8 *from;
      guint8 *to;
      gsize from_n = 0, to_n = 0;
      int nw, nh;

      if (src == NULL)
        continue;
      lrg_image_layer_get_offset (l, &ox, &oy);
      lw = grl_image_get_width (src);
      lh = grl_image_get_height (src);
      x0 = MAX ((gint64) x, ox);
      y0 = MAX ((gint64) y, oy);
      x1 = MIN ((gint64) x + w, (gint64) ox + lw);
      y1 = MIN ((gint64) y + h, (gint64) oy + lh);
      any = x1 > x0 && y1 > y0;
      fills = ox <= 0 && oy <= 0 && (gint64) ox + lw >= cw
              && (gint64) oy + lh >= ch;
      /* A layer that is wholly outside becomes an empty full one. */
      if (fills || !any)
        { fx = x; fy = y; nw = w; nh = h; }
      else
        { fx = x0; fy = y0; nw = (int) (x1 - x0); nh = (int) (y1 - y0); }
      k->img = grl_image_new_color (nw, nh, &clear);
      k->x = (int) (fx - x);
      k->y = (int) (fy - y);
      if (!any)
        continue;
      /* Layers are always packed RGBA8. */
      from = grl_image_get_pixels (src, &from_n);
      to = grl_image_get_pixels (k->img, &to_n);
      if (from == NULL || to == NULL || from_n < (gsize) lw * lh * 4
          || to_n < (gsize) nw * nh * 4)
        continue;
      for (row = y0; row < y1; row++)
        memcpy (to + ((gsize) (row - fy) * nw + (gsize) (x0 - fx)) * 4,
                from + ((gsize) (row - oy) * lw + (gsize) (x0 - ox)) * 4,
                (gsize) (x1 - x0) * 4);
    }
  ie_layers_install (d, w, h, new);
  return TRUE;
}

void
cmacs_imgedit_doc_rotate (CmacsImgeditDoc *d, gboolean clockwise)
{
  int cw, ch;
  guint i, n;

  if (d == NULL)
    return;
  cw = lrg_image_document_get_width (d->doc);
  ch = lrg_image_document_get_height (d->doc);
  n = lrg_image_document_get_n_layers (d->doc);
  lrg_image_document_rotate (d->doc, clockwise);
  for (i = 0; i < n; i++)
    {
      LrgImageLayer *l = lrg_image_document_get_layer (d->doc, i);
      GrlImage *img = l ? lrg_image_layer_get_image (l) : NULL;
      int ox = 0, oy = 0;

      if (img == NULL)
        continue;
      /* IMG is turned already: its width was the layer's height. */
      lrg_image_layer_get_offset (l, &ox, &oy);
      if (clockwise)
        lrg_image_layer_set_offset (l, ch - oy - grl_image_get_width (img),
                                    ox);
      else
        lrg_image_layer_set_offset (l, oy,
                                    cw - ox - grl_image_get_height (img));
    }
  lrg_image_document_mark_dirty (d->doc);
}

/* ── Sprite mode: slice-to-grid, onion-skin, palette, indexed PNG ────────
 * slice_grid rebuilds the document IN PLACE (never replaces d->doc, so the
 * viewport's borrowed pointer stays valid): COLSxROWS cells of the flattened
 * image become the layer stack (frame 1 bottom .. frame N top). */
gboolean
cmacs_imgedit_doc_slice_grid (CmacsImgeditDoc *d, int cols, int rows)
{
  GrlImage *flat;
  GrlImage **cells;
  int w, h, cw, ch, total, i, r, c;
  gboolean onion;

  if (!d || cols < 1 || rows < 1)
    return FALSE;
  /* No more cells than pixels, and no ghosts in the frames. */
  if ((gint64) cols * rows > (gint64) lrg_image_document_get_width (d->doc)
                             * lrg_image_document_get_height (d->doc))
    return FALSE;
  onion = ie_onion_suspend (d);
  flat = grl_image_copy (lrg_image_document_flatten (d->doc));
  if (flat == NULL)
    { ie_onion_resume (d, onion); return FALSE; }
  w = grl_image_get_width (flat);
  h = grl_image_get_height (flat);
  cw = w / cols; ch = h / rows;
  if (cw < 1 || ch < 1)
    { g_object_unref (flat); ie_onion_resume (d, onion); return FALSE; }
  total = cols * rows;
  cells = g_new0 (GrlImage *, total);
  for (r = 0; r < rows; r++)
    for (c = 0; c < cols; c++)
      {
        g_autoptr (GrlRectangle) rect =
          grl_rectangle_new ((gfloat) (c * cw), (gfloat) (r * ch),
                             (gfloat) cw, (gfloat) ch);
        cells[r * cols + c] = grl_image_from_region (flat, rect);
      }
  g_object_unref (flat);
  /* Reduce to one layer, crop the doc to cell size, then repopulate. */
  while (lrg_image_document_get_n_layers (d->doc) > 1)
    lrg_image_document_remove_layer (d->doc,
      lrg_image_document_get_n_layers (d->doc) - 1);
  cmacs_imgedit_doc_crop (d, 0, 0, cw, ch);
  if (cells[0])
    {
      LrgImageLayer *l = lrg_image_document_get_layer (d->doc, 0);

      lrg_image_layer_set_image (l, cells[0]);
      lrg_image_layer_set_offset (l, 0, 0);
    }
  for (i = 1; i < total; i++)
    {
      char name[32];
      g_snprintf (name, sizeof name, "frame %d", i + 1);
      if (cells[i])
        lrg_image_document_add_layer_for_image (d->doc, cells[i], name);
    }
  for (i = 0; i < total; i++)
    if (cells[i]) g_object_unref (cells[i]);
  g_free (cells);
  cmacs_imgedit_doc_select_none (d);
  lrg_image_document_set_active_index (d->doc, 0);
  lrg_image_document_mark_dirty (d->doc);
  ie_onion_resume (d, onion);
  return TRUE;
}

/* Onion-skin display: the active layer solid, the frames next to it ghosted.
   Every layer's own visibility and opacity are kept aside and come back when
   it is turned off.  */
void
cmacs_imgedit_doc_onion_skin (CmacsImgeditDoc *d, gboolean on,
                             double prev_op, double next_op)
{
  if (!d)
    return;
  ie_onion_lift (d);
  if (!on)
    return;
  d->onion_prev = prev_op;
  d->onion_next = next_op;
  ie_onion_lay (d);
}

/* Extract a MAX_COLORS palette (median-cut) of the flattened doc into OUT_RGB
   (3 bytes/entry); returns the number of colours. */
int
cmacs_imgedit_doc_palette (CmacsImgeditDoc *d, int max_colors, guint8 *out_rgb)
{
  GrlImage *flat;
  const guint8 *px;
  gsize n = 0;
  int w, h, nc;
  guint8 pal[768];
  gboolean onion;

  if (!d || !out_rgb) return 0;
  onion = ie_onion_suspend (d);
  flat = lrg_image_document_flatten (d->doc);
  ie_onion_resume (d, onion);   /* FLAT stays as it is until the next one */
  if (flat == NULL) return 0;
  px = grl_image_get_pixels (flat, &n);
  w = grl_image_get_width (flat);
  h = grl_image_get_height (flat);
  if (px == NULL) return 0;
  if (max_colors < 2) max_colors = 2;
  if (max_colors > 256) max_colors = 256;
  nc = grl_gif_median_cut (px, w * h, max_colors, pal);
  if (nc > 0)
    memcpy (out_rgb, pal, (gsize) nc * 3);
  return nc;
}

/* Export the flattened doc quantized to a MAX_COLORS median-cut palette
   (Floyd–Steinberg dithered).  We map to the palette ourselves and write a
   normal (24-bit) PNG: graylib's true PNG-8 writer (rpng_save_image_indexed)
   is broken beyond a NULL-deref, so a colour-reduced RGBA PNG is the robust
   result -- same palette, standard container. */
gboolean
cmacs_imgedit_doc_export_indexed_png (CmacsImgeditDoc *d, const char *path,
                                     int max_colors, char **error_msg)
{
  GrlImage *flat, *out;
  GrlColor transparent = { 0, 0, 0, 0 };
  guint8 pal[768];
  const guint8 *px;
  guint8 *op, *indices;
  gsize n = 0, on = 0, i;
  int w, h, nc;
  gboolean ok, onion;
  char *tmp;

  if (!d || !path) return FALSE;
  onion = ie_onion_suspend (d);
  flat = lrg_image_document_flatten (d->doc);
  ie_onion_resume (d, onion);   /* FLAT stays as it is until the next one */
  if (flat == NULL) return FALSE;
  px = grl_image_get_pixels (flat, &n);
  w = grl_image_get_width (flat);
  h = grl_image_get_height (flat);
  if (px == NULL) return FALSE;
  if (max_colors < 2) max_colors = 2;
  if (max_colors > 256) max_colors = 256;
  nc = grl_gif_median_cut (px, w * h, max_colors, pal);
  if (nc <= 0)
    { if (error_msg) *error_msg = g_strdup ("quantization failed");
      return FALSE; }
  /* Map every pixel to its nearest palette entry (dithered). */
  indices = g_new0 (guint8, (gsize) w * h);
  grl_gif_map_indices (px, w, h, pal, nc, GRL_GIF_DITHER_FLOYD_STEINBERG,
                       -1, 0, indices);
  out = grl_image_new_color (w, h, &transparent);
  op = grl_image_get_pixels (out, &on);
  if (op != NULL)
    for (i = 0; i < (gsize) w * h; i++)
      {
        guint8 idx = indices[i];
        op[i*4]   = pal[idx*3];
        op[i*4+1] = pal[idx*3+1];
        op[i*4+2] = pal[idx*3+2];
        op[i*4+3] = px[i*4+3];        /* keep original alpha */
      }
  g_free (indices);
  tmp = cmacs_media_save_begin (path);
  ok = grl_image_export (out, tmp);
  g_object_unref (out);
  if (!ok && error_msg)
    *error_msg = g_strdup_printf ("could not export image to '%s'", path);
  return cmacs_media_save_end (tmp, path, ok, error_msg);
}

/* Compute a 256-bin histogram of the flattened document.  CHANNEL: 0 luma,
   1 red, 2 green, 3 blue.  BINS must hold 256 ints. */
void
cmacs_imgedit_doc_histogram (CmacsImgeditDoc *d, int channel, int *bins)
{
  GrlImage *flat;
  const guint8 *px;
  gsize n = 0, i;
  gboolean onion;
  if (!d || !bins) return;
  memset (bins, 0, 256 * sizeof (int));
  onion = ie_onion_suspend (d);
  flat = lrg_image_document_flatten (d->doc);
  ie_onion_resume (d, onion);   /* FLAT stays as it is until the next one */
  if (flat == NULL) return;
  px = grl_image_get_pixels (flat, &n);
  if (px == NULL) return;
  for (i = 0; i + 3 < n; i += 4)
    {
      int v;
      if (channel == 1) v = px[i];
      else if (channel == 2) v = px[i + 1];
      else if (channel == 3) v = px[i + 2];
      else v = (px[i] * 299 + px[i + 1] * 587 + px[i + 2] * 114) / 1000;
      if (v < 0) v = 0; if (v > 255) v = 255;
      bins[v]++;
    }
}

/* ── Selection (rectangular, magic-wand) + selection-constrained ops ─────
 * The selection is a doc-sized mask (255 = selected).  Fill/clear/crop honour
 * it; the viewport shows its bounding box as a marquee. */

static void
sel_ensure (CmacsImgeditDoc *d)
{
  int w = lrg_image_document_get_width (d->doc);
  int h = lrg_image_document_get_height (d->doc);
  if (d->sel != NULL && (d->sel_w != w || d->sel_h != h))
    g_clear_pointer (&d->sel, g_free);
  if (d->sel == NULL)
    { d->sel = g_malloc0 ((gsize) w * h); d->sel_w = w; d->sel_h = h; }
}

void
cmacs_imgedit_doc_select_none (CmacsImgeditDoc *d)
{ if (d) g_clear_pointer (&d->sel, g_free); }

void
cmacs_imgedit_doc_select_all (CmacsImgeditDoc *d)
{
  if (!d) return;
  sel_ensure (d);
  memset (d->sel, 255, (gsize) d->sel_w * d->sel_h);
}

void
cmacs_imgedit_doc_select_rect (CmacsImgeditDoc *d, int x, int y, int w, int h)
{
  int yy, xx;
  if (!d) return;
  sel_ensure (d);
  memset (d->sel, 0, (gsize) d->sel_w * d->sel_h);
  for (yy = MAX (0, y); yy < MIN (d->sel_h, y + h); yy++)
    for (xx = MAX (0, x); xx < MIN (d->sel_w, x + w); xx++)
      d->sel[(gsize) yy * d->sel_w + xx] = 255;
}

void
cmacs_imgedit_doc_select_invert (CmacsImgeditDoc *d)
{
  gsize i, n;
  if (!d) return;
  sel_ensure (d);
  n = (gsize) d->sel_w * d->sel_h;
  for (i = 0; i < n; i++)
    d->sel[i] = 255 - d->sel[i];
}

/* TRUE when the RGBA pixel at P is within TOLERANCE of REF, per channel. */
static inline gboolean
wand_matches (const guint8 *p, const guint8 *ref, int tolerance)
{
  return (ABS ((int) p[0] - ref[0]) <= tolerance
          && ABS ((int) p[1] - ref[1]) <= tolerance
          && ABS ((int) p[2] - ref[2]) <= tolerance
          && ABS ((int) p[3] - ref[3]) <= tolerance);
}

/* Magic-wand: flood-select from (X,Y) on the flattened image within TOLERANCE.

   A pixel is marked selected when it is PUSHED, not when it is popped, so
   it enters the stack at most once and w*h entries are always enough.
   Marking on pop let each pixel be pushed by all four neighbours, which
   ran off the end of the stack on any flat area.  */
void
cmacs_imgedit_doc_select_wand (CmacsImgeditDoc *d, int x, int y, int tolerance)
{
  GrlImage *flat;
  const guint8 *px;
  gsize n = 0;
  int w, h;
  guint8 ref[4];
  int *stack;
  gsize sp = 0;

  if (!d) return;
  sel_ensure (d);
  memset (d->sel, 0, (gsize) d->sel_w * d->sel_h);
  flat = lrg_image_document_flatten (d->doc);
  if (flat == NULL) return;
  px = grl_image_get_pixels (flat, &n);
  w = grl_image_get_width (flat);
  h = grl_image_get_height (flat);
  if (px == NULL || x < 0 || y < 0 || x >= w || y >= h
      || n < (gsize) w * h * 4)
    return;
  memcpy (ref, px + ((gsize) y * w + x) * 4, sizeof ref);
  tolerance = MAX (0, tolerance);       /* the seed always matches itself */
  stack = g_new (int, (gsize) w * h);
  d->sel[(gsize) y * w + x] = 255;
  stack[sp++] = y * w + x;
  while (sp > 0)
    {
      int idx = stack[--sp], cx = idx % w, cy = idx / w;
      const int next[4] = { cx > 0 ? idx - 1 : -1, cx < w - 1 ? idx + 1 : -1,
                            cy > 0 ? idx - w : -1, cy < h - 1 ? idx + w : -1 };
      for (int i = 0; i < 4; i++)
        if (next[i] >= 0 && !d->sel[next[i]]
            && wand_matches (px + (gsize) next[i] * 4, ref, tolerance))
          {
            d->sel[next[i]] = 255;
            stack[sp++] = next[i];
          }
    }
  g_free (stack);
}

gboolean
cmacs_imgedit_doc_selection_bbox (CmacsImgeditDoc *d, int *x, int *y,
                                  int *w, int *h)
{
  int minx, miny, maxx, maxy, xx, yy;
  gboolean any = FALSE;
  if (!d || !d->sel) return FALSE;
  minx = d->sel_w; miny = d->sel_h; maxx = -1; maxy = -1;
  for (yy = 0; yy < d->sel_h; yy++)
    for (xx = 0; xx < d->sel_w; xx++)
      if (d->sel[(gsize) yy * d->sel_w + xx])
        { any = TRUE;
          minx = MIN (minx, xx); miny = MIN (miny, yy);
          maxx = MAX (maxx, xx); maxy = MAX (maxy, yy); }
  if (!any) return FALSE;
  if (x) *x = minx; if (y) *y = miny;
  if (w) *w = maxx - minx + 1; if (h) *h = maxy - miny + 1;
  return TRUE;
}

/* Fill (or, with a==0 r==g==b==0, clear) the active layer inside the
   selection.  With no selection, affects the whole layer. */
void
cmacs_imgedit_doc_selection_fill (CmacsImgeditDoc *d,
                                  guint8 r, guint8 g, guint8 b, guint8 a)
{
  GrlImage *img = editable_image (d);
  guint8 *p;
  gsize np = 0, i;
  int w, h, x, y;
  if (img == NULL) return;
  p = grl_image_get_pixels (img, &np);
  w = grl_image_get_width (img);
  h = grl_image_get_height (img);
  if (p == NULL) return;
  for (y = 0; y < h; y++)
    for (x = 0; x < w; x++)
      {
        if (d->sel != NULL && x < d->sel_w && y < d->sel_h
            && d->sel[(gsize) y * d->sel_w + x] == 0)
          continue;
        i = ((gsize) y * w + x) * 4;
        p[i] = r; p[i + 1] = g; p[i + 2] = b; p[i + 3] = a;
      }
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_selection_crop (CmacsImgeditDoc *d)
{
  int x, y, w, h;
  if (!d) return;
  if (cmacs_imgedit_doc_selection_bbox (d, &x, &y, &w, &h))
    { cmacs_imgedit_doc_crop (d, x, y, w, h);
      cmacs_imgedit_doc_select_none (d); }
}

/* Export the layer stack as an animated GIF: each layer is one frame, shown
   in isolation (bottom to top), at DELAY_CS centiseconds per frame. */
gboolean
cmacs_imgedit_doc_export_gif (CmacsImgeditDoc *d, const char *path,
                             int delay_cs, char **error_msg)
{
  int w, h;
  guint n, i, frame;
  gboolean *vis;
  gboolean ok = TRUE, onion;
  char *tmp;
  GrlGifWriter *gw;
  g_autoptr (GError) err = NULL;

  if (d == NULL || path == NULL)
    return FALSE;
  w = lrg_image_document_get_width (d->doc);
  h = lrg_image_document_get_height (d->doc);
  n = lrg_image_document_get_n_layers (d->doc);
  if (n == 0)
    { if (error_msg) *error_msg = g_strdup ("no layers"); return FALSE; }
  tmp = cmacs_media_save_begin (path);
  gw = grl_gif_writer_new (tmp, w, h, 0 /* loop forever */, &err);
  if (gw == NULL)
    { if (error_msg)
        *error_msg = g_strdup (err ? err->message : "GIF open failed");
      return cmacs_media_save_end (tmp, path, FALSE, error_msg); }
  onion = ie_onion_suspend (d);
  /* Save current visibility, then render each layer in isolation. */
  vis = g_new (gboolean, n);
  for (i = 0; i < n; i++)
    vis[i] = lrg_image_layer_get_visible (lrg_image_document_get_layer (d->doc,
                                                                        i));
  for (frame = 0; frame < n && ok; frame++)
    {
      GrlImage *flat;
      for (i = 0; i < n; i++)
        lrg_image_layer_set_visible (lrg_image_document_get_layer (d->doc, i),
                                     i == frame);
      lrg_image_document_mark_dirty (d->doc);
      flat = lrg_image_document_flatten (d->doc);   /* transfer none */
      if (flat == NULL
          || !grl_gif_writer_add_frame (gw, flat, delay_cs > 0 ? delay_cs : 10,
                                        &err))
        ok = FALSE;
    }
  /* Restore visibility. */
  for (i = 0; i < n; i++)
    lrg_image_layer_set_visible (lrg_image_document_get_layer (d->doc, i),
                                 vis[i]);
  lrg_image_document_mark_dirty (d->doc);
  g_free (vis);
  ie_onion_resume (d, onion);
  if (!grl_gif_writer_close (gw, &err))
    ok = FALSE;
  g_object_unref (gw);
  if (!ok && error_msg)
    *error_msg = g_strdup (err ? err->message : "GIF write failed");
  return cmacs_media_save_end (tmp, path, ok, error_msg);
}

/* ── Vector paths: cubic Bézier + SVG import (active layer) ─────────────── */
void
cmacs_imgedit_doc_bezier (CmacsImgeditDoc *d, int x0, int y0, int x1, int y1,
                          int x2, int y2, int x3, int y3, int thickness)
{
  GrlImage *img = editable_image (d);
  g_autoptr (GrlVector2) p0 = NULL, p1 = NULL, p2 = NULL, p3 = NULL;

  if (img == NULL)
    return;
  p0 = grl_vector2_new ((gfloat) x0, (gfloat) y0);
  p1 = grl_vector2_new ((gfloat) x1, (gfloat) y1);
  p2 = grl_vector2_new ((gfloat) x2, (gfloat) y2);
  p3 = grl_vector2_new ((gfloat) x3, (gfloat) y3);
  grl_image_set_blend_mode (img, d->draw_blend);
  grl_image_draw_bezier (img, p0, p1, p2, p3, MAX (1, thickness),
                         &d->draw_color);
  grl_image_set_blend_mode (img, GRL_IMAGE_BLEND_REPLACE);
  lrg_image_document_mark_dirty (d->doc);
}

/* Render an SVG file onto the active layer at DPI (0 -> 96). */
gboolean
cmacs_imgedit_doc_import_svg (CmacsImgeditDoc *d, const char *path,
                             double dpi, char **error_msg)
{
  GrlImage *img = editable_image (d);
  GrlVectorShape **shapes;
  guint n = 0, i;
  g_autoptr (GError) err = NULL;

  if (img == NULL)
    { if (error_msg) *error_msg = g_strdup ("no editable layer"); return FALSE; }
  shapes = grl_svg_load_from_file (path, (gfloat) (dpi > 0 ? dpi : 96.0),
                                   &n, &err);
  if (shapes == NULL)
    { if (error_msg)
        *error_msg = g_strdup (err ? err->message : "SVG parse failed");
      return FALSE; }
  grl_image_set_blend_mode (img, GRL_IMAGE_BLEND_OVER);
  grl_image_draw_svg_shapes (img, shapes, n);
  grl_image_set_blend_mode (img, GRL_IMAGE_BLEND_REPLACE);
  for (i = 0; i < n; i++)
    grl_vector_shape_free (shapes[i]);
  g_free (shapes);
  lrg_image_document_mark_dirty (d->doc);
  return TRUE;
}

/* ── Active-layer gradient fill ────────────────────────────────────────── */
void
cmacs_imgedit_doc_gradient (CmacsImgeditDoc *d, gboolean radial,
                            gboolean vertical,
                            guint8 ar, guint8 ag, guint8 ab, guint8 aa,
                            guint8 br, guint8 bg, guint8 bb, guint8 ba)
{
  GrlImage *img = editable_image (d);
  GrlColor ca, cb;
  int w, h;

  if (img == NULL) return;
  w = grl_image_get_width (img);
  h = grl_image_get_height (img);
  ca.r = ar; ca.g = ag; ca.b = ab; ca.a = aa;
  cb.r = br; cb.g = bg; cb.b = bb; cb.a = ba;
  if (radial)
    grl_image_draw_gradient_radial (img, w / 2, h / 2, (w < h ? w : h) / 2,
                                    &ca, &cb);
  else
    {
      g_autoptr (GrlRectangle) rect =
        grl_rectangle_new (0.0f, 0.0f, (gfloat) w, (gfloat) h);
      grl_image_draw_gradient_rect (img, rect, &ca, &cb,
                                    vertical ? GRL_GRADIENT_AXIS_VERTICAL
                                             : GRL_GRADIENT_AXIS_HORIZONTAL);
    }
  lrg_image_document_mark_dirty (d->doc);
}

/* ── Active-layer filters ──────────────────────────────────────────────── */
void
cmacs_imgedit_doc_blur (CmacsImgeditDoc *d, int radius)
{
  GrlImage *img = editable_image (d);
  if (img == NULL || radius <= 0) return;
  grl_image_blur_box (img, radius);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_bloom (CmacsImgeditDoc *d, int threshold, int blur_radius,
                         double intensity)
{
  GrlImage *img = editable_image (d);
  if (img == NULL) return;
  grl_image_apply_bloom (img, (guint8) threshold, blur_radius,
                         (gfloat) intensity);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_noise (CmacsImgeditDoc *d, double amplitude,
                         double frequency, guint32 seed)
{
  GrlImage *img = editable_image (d);
  if (img == NULL) return;
  grl_image_apply_noise (img, GRL_NOISE_BLEND_OVERLAY, (gfloat) amplitude,
                         (gfloat) frequency, seed);
  lrg_image_document_mark_dirty (d->doc);
}

static guint8 *ie_layer_buf (CmacsImgeditDoc *d, int *w, int *h, gsize *n);

/* Gaussian blur through libregnum's CPU post-processing stack: an LrgBlur
   (separable, 2 RADIUS + 1 taps per pass, renormalised Gaussian of
   SIGMA, 0 = radius / 2) in an LrgPostProcessor, applied straight to the
   layer image (lrg_post_processor_apply_to_image needs no GL context).
   Unlike the box blur it has no square ringing artefacts.  Colour and
   alpha are filtered independently, as the box blur does. */
gboolean
cmacs_imgedit_doc_gaussian_blur (CmacsImgeditDoc *d, int radius, double sigma,
                                 char **error_msg)
{
  GrlImage *img = editable_image (d);
  g_autoptr (LrgPostProcessor) pp = NULL;
  g_autoptr (LrgBlur) blur = NULL;
  g_autoptr (GError) err = NULL;

  if (img == NULL || radius <= 0)
    return FALSE;
  pp = lrg_post_processor_new ((guint) grl_image_get_width (img),
                               (guint) grl_image_get_height (img));
  blur = lrg_blur_new ();
  lrg_blur_set_radius (blur, (guint) radius);
  lrg_blur_set_sigma (blur, (gfloat) (sigma > 0.0 ? sigma : 0.0));
  lrg_post_processor_add_effect (pp, LRG_POST_EFFECT (blur));
  if (!lrg_post_processor_apply_to_image (pp, img, 0.0f, &err))
    {
      if (error_msg)
        *error_msg = g_strdup (err ? err->message : "gaussian blur failed");
      return FALSE;
    }
  lrg_image_document_mark_dirty (d->doc);
  return TRUE;
}

/* High-quality resize.  FILTER is 0 box, 1 Mitchell, 2 Lanczos-3
   (LrgResampleFilter).  lrg_image_downsample() only shrinks by a whole
   factor, so each layer is first shrunk in linear light by the largest
   factor that keeps it at least as big as it should be, and the remaining
   (< 2x) step, if any, is the ordinary bilinear resize.  Enlarging has
   nothing to gain from these filters and takes the bilinear path alone. */
gboolean
cmacs_imgedit_doc_resize_filtered (CmacsImgeditDoc *d, int w, int h,
                                   int filter)
{
  return ie_resize (d, w, h, CLAMP (filter, 0, 2));
}

/* Procedural noise from libregnum's lrg-noise.h.  KIND 1 is simplex,
   2 band-limited fBm of simplex (OCTAVES, lacunarity 2, gain 0.5; the
   footprint is one pixel in noise space, so octaves finer than a pixel
   fade out instead of aliasing).  Noise space is pixel * FREQUENCY / 16,
   so FREQUENCY 1 gives features about 16 pixels across.  The field is
   overlay-blended onto RGB with strength AMPLITUDE (0..1): a noise value
   of 0 leaves a pixel unchanged.  Alpha is preserved.  KIND 0 is the
   original value-noise overlay (cmacs_imgedit_doc_noise). */
void
cmacs_imgedit_doc_noise_ex (CmacsImgeditDoc *d, int kind, double amplitude,
                            double frequency, guint32 seed, int octaves)
{
  int w, h, x, y, c;
  gsize n;
  guint8 *p;
  gfloat scale, amt;

  if (kind <= 0)
    {
      cmacs_imgedit_doc_noise (d, amplitude, frequency, seed);
      return;
    }
  p = ie_layer_buf (d, &w, &h, &n);
  if (p == NULL)
    return;
  scale = (gfloat) ((frequency > 0.0 ? frequency : 1.0) / 16.0);
  amt = (gfloat) CLAMP (amplitude, 0.0, 1.0);
  if (octaves < 1)
    octaves = 5;
  for (y = 0; y < h; y++)
    for (x = 0; x < w; x++)
      {
        gsize i = ((gsize) y * (gsize) w + (gsize) x) * 4;
        gfloat nx = ((gfloat) x + 0.5f) * scale;
        gfloat ny = ((gfloat) y + 0.5f) * scale;
        gfloat v = (kind == 1)
                   ? lrg_noise_simplex2 (nx, ny, seed)
                   : lrg_noise_fbm2 (nx, ny, octaves, 2.0f, 0.5f, scale,
                                     seed);
        gfloat b = 0.5f + 0.5f * v;   /* blend layer, 0.5 = neutral */

        if (i + 3 >= n)
          break;
        for (c = 0; c < 3; c++)
          {
            gfloat a = p[i + c] / 255.0f;
            gfloat o = (a < 0.5f) ? 2.0f * a * b
                                  : 1.0f - 2.0f * (1.0f - a) * (1.0f - b);
            gfloat r = a + (o - a) * amt;
            p[i + c] = (guint8) CLAMP ((int) (r * 255.0f + 0.5f), 0, 255);
          }
      }
  lrg_image_document_mark_dirty (d->doc);
}

/* ── Pixel-buffer filters (operate on the active layer's live RGBA8 buffer) ─
 * grl_image_get_pixels returns the tightly-packed, mutable buffer, so these
 * run directly on it with no extra copy (except the convolutions, which read
 * a snapshot).  Alpha is preserved throughout. */

/* Active-layer RGBA8 buffer + dimensions, or NULL. */
static guint8 *
ie_layer_buf (CmacsImgeditDoc *d, int *w, int *h, gsize *n)
{
  GrlImage *img = editable_image (d);
  if (img == NULL)
    return NULL;
  *w = grl_image_get_width (img);
  *h = grl_image_get_height (img);
  return grl_image_get_pixels (img, n);
}

void
cmacs_imgedit_doc_threshold (CmacsImgeditDoc *d, int level)
{
  int w, h; gsize n, i; guint8 *p = ie_layer_buf (d, &w, &h, &n);
  if (p == NULL) return;
  for (i = 0; i + 3 < n; i += 4)
    {
      int luma = (p[i] * 299 + p[i + 1] * 587 + p[i + 2] * 114) / 1000;
      guint8 v = (luma >= level) ? 255 : 0;
      p[i] = p[i + 1] = p[i + 2] = v;      /* alpha p[i+3] kept */
    }
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_posterize (CmacsImgeditDoc *d, int levels)
{
  int w, h, c; gsize n, i; guint8 *p = ie_layer_buf (d, &w, &h, &n);
  if (p == NULL) return;
  if (levels < 2) levels = 2;
  for (i = 0; i + 3 < n; i += 4)
    for (c = 0; c < 3; c++)
      {
        int q = (p[i + c] * (levels - 1) + 127) / 255;   /* nearest bucket */
        p[i + c] = (guint8) (q * 255 / (levels - 1));
      }
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_pixelate (CmacsImgeditDoc *d, int size)
{
  int w, h, bx, by, xx, yy; gsize n; guint8 *p = ie_layer_buf (d, &w, &h, &n);
  if (p == NULL || size < 2) return;
  for (by = 0; by < h; by += size)
    for (bx = 0; bx < w; bx += size)
      {
        long sr = 0, sg = 0, sb = 0, sa = 0, cnt = 0;
        int ex = (bx + size < w) ? bx + size : w;
        int ey = (by + size < h) ? by + size : h;
        for (yy = by; yy < ey; yy++)
          for (xx = bx; xx < ex; xx++)
            { gsize i = ((gsize) yy * w + xx) * 4;
              sr += p[i]; sg += p[i+1]; sb += p[i+2]; sa += p[i+3]; cnt++; }
        if (cnt == 0) continue;
        for (yy = by; yy < ey; yy++)
          for (xx = bx; xx < ex; xx++)
            { gsize i = ((gsize) yy * w + xx) * 4;
              p[i] = sr/cnt; p[i+1] = sg/cnt; p[i+2] = sb/cnt; p[i+3] = sa/cnt; }
      }
  lrg_image_document_mark_dirty (d->doc);
}

/* 3x3 convolution reading a snapshot; alpha preserved.  DIV/BIAS post-scale. */
static void
ie_convolve3 (CmacsImgeditDoc *d, const int k[9], int divisor, int bias)
{
  int w, h, x, y, dx, dy; gsize n; guint8 *p = ie_layer_buf (d, &w, &h, &n);
  guint8 *src;
  if (p == NULL) return;
  if (divisor == 0) divisor = 1;
  src = g_memdup2 (p, n);
  for (y = 0; y < h; y++)
    for (x = 0; x < w; x++)
      {
        int cr = 0, cg = 0, cb = 0, ki = 0;
        for (dy = -1; dy <= 1; dy++)
          for (dx = -1; dx <= 1; dx++, ki++)
            {
              int sx = CLAMP (x + dx, 0, w - 1);
              int sy = CLAMP (y + dy, 0, h - 1);
              gsize si = ((gsize) sy * w + sx) * 4;
              cr += src[si] * k[ki];
              cg += src[si + 1] * k[ki];
              cb += src[si + 2] * k[ki];
            }
        gsize i = ((gsize) y * w + x) * 4;
        p[i]     = CLAMP (cr / divisor + bias, 0, 255);
        p[i + 1] = CLAMP (cg / divisor + bias, 0, 255);
        p[i + 2] = CLAMP (cb / divisor + bias, 0, 255);
      }
  g_free (src);
  lrg_image_document_mark_dirty (d->doc);
}

void
cmacs_imgedit_doc_sharpen (CmacsImgeditDoc *d)
{
  static const int k[9] = { 0, -1, 0, -1, 5, -1, 0, -1, 0 };
  ie_convolve3 (d, k, 1, 0);
}

void
cmacs_imgedit_doc_edge_detect (CmacsImgeditDoc *d)
{
  static const int k[9] = { -1, -1, -1, -1, 8, -1, -1, -1, -1 };
  ie_convolve3 (d, k, 1, 0);
}

void
cmacs_imgedit_doc_emboss (CmacsImgeditDoc *d)
{
  static const int k[9] = { -2, -1, 0, -1, 1, 1, 0, 1, 2 };
  ie_convolve3 (d, k, 1, 128);
}

void
cmacs_imgedit_doc_saturation (CmacsImgeditDoc *d, double factor)
{
  int w, h; gsize n, i; guint8 *p = ie_layer_buf (d, &w, &h, &n);
  if (p == NULL) return;
  for (i = 0; i + 3 < n; i += 4)
    {
      double luma = 0.299 * p[i] + 0.587 * p[i + 1] + 0.114 * p[i + 2];
      p[i]     = CLAMP ((int) (luma + (p[i]     - luma) * factor), 0, 255);
      p[i + 1] = CLAMP ((int) (luma + (p[i + 1] - luma) * factor), 0, 255);
      p[i + 2] = CLAMP ((int) (luma + (p[i + 2] - luma) * factor), 0, 255);
    }
  lrg_image_document_mark_dirty (d->doc);
}

gboolean
cmacs_imgedit_doc_get_pixel (CmacsImgeditDoc *d, int x, int y,
                             guint8 *r, guint8 *g, guint8 *b, guint8 *a)
{
  GrlColor col = { 0, 0, 0, 0 };

  if (d == NULL)
    return FALSE;
  if (!lrg_image_document_get_pixel (d->doc, x, y, &col))
    return FALSE;
  if (r) *r = col.r;
  if (g) *g = col.g;
  if (b) *b = col.b;
  if (a) *a = col.a;
  return TRUE;
}

/* Keep the undo steps of D within BUDGET bytes, at 4 bytes per pixel and
   layer: a big picture keeps fewer steps than a sprite, but always some.  */
static void
ie_undo_bound (CmacsImgeditDoc *d, gsize budget)
{
  gsize layer = (gsize) lrg_image_document_get_width (d->doc)
                * (gsize) lrg_image_document_get_height (d->doc) * 4;
  guint limit = (guint) CLAMP (budget / MAX (layer, 1), 4, 256);

  if (limit != lrg_image_document_get_undo_limit (d->doc))
    lrg_image_document_set_undo_limit (d->doc, limit);
}

void
cmacs_imgedit_doc_push_undo (CmacsImgeditDoc *d, gsize budget)
{
  if (d == NULL)
    return;
  ie_undo_bound (d, budget);
  lrg_image_document_push_undo (d->doc);
}

/* A step of the whole document must not remember the ghosts of onion skin,
   and one that is undone must not be shown without them.  */
void
cmacs_imgedit_doc_push_document_undo (CmacsImgeditDoc *d, gsize budget)
{
  gboolean onion;

  if (d == NULL)
    return;
  onion = d->onion != NULL;
  ie_onion_lift (d);
  ie_undo_bound (d, budget);
  lrg_image_document_push_document_undo (d->doc);
  if (onion)
    ie_onion_lay (d);
}

guint
cmacs_imgedit_doc_undo_limit (CmacsImgeditDoc *d)
{
  return d ? lrg_image_document_get_undo_limit (d->doc) : 0;
}

static gboolean
ie_undo_step (CmacsImgeditDoc *d, gboolean (*step) (LrgImageDocument *))
{
  gboolean onion, done;

  if (d == NULL)
    return FALSE;
  onion = d->onion != NULL;
  ie_onion_lift (d);
  done = step (d->doc);
  if (onion)
    ie_onion_lay (d);
  /* the mask is of a canvas that may be gone */
  if (d->sel != NULL
      && (d->sel_w != lrg_image_document_get_width (d->doc)
          || d->sel_h != lrg_image_document_get_height (d->doc)))
    g_clear_pointer (&d->sel, g_free);
  return done;
}

gboolean
cmacs_imgedit_doc_undo (CmacsImgeditDoc *d)
{
  return ie_undo_step (d, lrg_image_document_undo);
}

gboolean
cmacs_imgedit_doc_redo (CmacsImgeditDoc *d)
{
  return ie_undo_step (d, lrg_image_document_redo);
}

void
cmacs_imgedit_doc_set_blend_over_clear (CmacsImgeditDoc *d, gboolean on)
{
  if (d)
    lrg_image_document_set_blend_over_clear (d->doc, on);
}

gboolean
cmacs_imgedit_doc_blend_over_clear (CmacsImgeditDoc *d)
{
  return d ? lrg_image_document_get_blend_over_clear (d->doc) : FALSE;
}

gboolean
cmacs_imgedit_doc_can_undo (CmacsImgeditDoc *d)
{
  return d ? lrg_image_document_can_undo (d->doc) : FALSE;
}

gboolean
cmacs_imgedit_doc_can_redo (CmacsImgeditDoc *d)
{
  return d ? lrg_image_document_can_redo (d->doc) : FALSE;
}

gboolean
cmacs_imgedit_doc_export (CmacsImgeditDoc *d, const char *path,
                          char **error_msg)
{
  gboolean ok, onion;
  char *tmp;

  if (d == NULL)
    return FALSE;
  tmp = cmacs_media_save_begin (path);
  onion = ie_onion_suspend (d);
  ok = lrg_image_document_export (d->doc, tmp, NULL);
  ie_onion_resume (d, onion);
  if (!ok && error_msg)
    *error_msg = g_strdup_printf ("could not export image to '%s'", path);
  return cmacs_media_save_end (tmp, path, ok, error_msg);
}

guint8 *
cmacs_imgedit_doc_export_png_bytes (CmacsImgeditDoc *d, gboolean as_shown,
                                    gsize *out_n)
{
  GrlImage *flat;
  gboolean onion;

  if (out_n)
    *out_n = 0;
  if (d == NULL)
    return NULL;
  onion = !as_shown && ie_onion_suspend (d);
  flat = lrg_image_document_flatten (d->doc);
  ie_onion_resume (d, onion);   /* FLAT stays as it is until the next one */
  if (flat == NULL)
    return NULL;
  /* g_malloc'd buffer; caller g_free's. */
  return grl_image_export_to_memory (flat, ".png", out_n);
}

const guint8 *
cmacs_imgedit_doc_flatten_pixels (CmacsImgeditDoc *d, int *w, int *h)
{
  GrlImage *flat;
  gsize n = 0;

  if (d == NULL)
    return NULL;
  flat = lrg_image_document_flatten (d->doc);
  if (flat == NULL)
    return NULL;
  if (w) *w = lrg_image_document_get_width (d->doc);
  if (h) *h = lrg_image_document_get_height (d->doc);
  return grl_image_get_pixels (flat, &n);
}

void *
cmacs_imgedit_doc_document (CmacsImgeditDoc *d)
{
  return d ? (void *) d->doc : NULL;
}

#endif /* HAVE_CMACS_IMGEDIT */
