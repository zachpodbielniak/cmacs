/* cmacs-gnuseye-render-internal.h --- render-half-only shared decls.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Declarations shared between the gnuseye render-half translation units
 * (cmacs-gnuseye-globe.c, -texture.c, -lines.c and -overlay-render.c),
 * all of which include <libregnum.h>.  Include this ONLY after
 * <libregnum.h>, and NEVER from a lisp.h translation unit -- raylib's
 * `Color' typedef clashes with pgtkgui.h's (the firewall documented in
 * cmacs-gnuseye.h). */

#ifndef CMACS_GNUSEYE_RENDER_INTERNAL_H
#define CMACS_GNUSEYE_RENDER_INTERNAL_H

#include <config.h>

#ifdef HAVE_CMACS_GNUSEYE

#include <glib.h>
#include "cmacs-libregnum-render.h"

/* ── Map textures (cmacs-gnuseye-texture.c) ─────────────────────────── */

typedef enum
{
  CMACS_GNUSEYE_TEX_COLOR = 0,  /* RGBA as in the file */
  CMACS_GNUSEYE_TEX_EARTH,      /* RGB; alpha = open water, from the colour */
  CMACS_GNUSEYE_TEX_GRAY,       /* luminance, one byte per texel */
  CMACS_GNUSEYE_TEX_RING        /* RGBA, clamped both ways */
} CmacsGnuseyeTexKind;

typedef struct _CmacsGnuseyeTex CmacsGnuseyeTex;
typedef void (*CmacsGnuseyeTexChanged) (CmacsGnuseyeTex *t, gpointer data);

extern CmacsGnuseyeTex *cmacs_gnuseye_tex_new (void);
extern CmacsGnuseyeTex *cmacs_gnuseye_tex_ref (CmacsGnuseyeTex *t);
extern void  cmacs_gnuseye_tex_unref (CmacsGnuseyeTex *t);
/* GL name, 0 while there is nothing to show. */
extern guint cmacs_gnuseye_tex_id (CmacsGnuseyeTex *t);
/* The file asked for last, or NULL. */
extern const char *cmacs_gnuseye_tex_path (CmacsGnuseyeTex *t);
/* FN runs on Emacs's thread whenever the GL name changes. */
extern void  cmacs_gnuseye_tex_set_changed (CmacsGnuseyeTex *t,
                                            CmacsGnuseyeTexChanged fn,
                                            gpointer data);
extern void  cmacs_gnuseye_tex_forget (CmacsGnuseyeTex *t, gpointer data);
/* Loads started and not finished. */
extern int   cmacs_gnuseye_tex_loads_pending (void);
/* Material map MAP of MODEL := T's current GL texture (or none). */
extern void  cmacs_gnuseye_tex_bind_map (CmacsGnuseyeTex *t, GrlModel *model,
                                         int map);
/* Decode PATH on a worker, at most MAX_W wide (0 = as it is), and swap it
 * in when it is all uploaded.  FALSE when PATH is not an image. */
extern gboolean cmacs_gnuseye_tex_load (CmacsGnuseyeTex *t, const char *path,
                                        int max_w, CmacsGnuseyeTexKind kind);
/* Small, synchronous, no mips: the procedural globe and the weather. */
extern void  cmacs_gnuseye_tex_upload_rgba (CmacsGnuseyeTex *t,
                                            const guint8 *px, int w, int h);

/* ── Lines (cmacs-gnuseye-lines.c) ──────────────────────────────────── */

/* Add one segment to R's line batch: the persistent one (coastlines), or
 * the per-tick one that clear_drawables drops.  WIDTH is in pixels.  FADE
 * > 0 hides the line from farther than that camera distance. */
typedef enum
{
  CMACS_GNUSEYE_LINE_PLAIN = 0,
  CMACS_GNUSEYE_LINE_SURFACE,   /* softens towards the limb of the globe */
  CMACS_GNUSEYE_LINE_TRAIL      /* dim on the far side */
} CmacsGnuseyeLineKind;

extern void cmacs_gnuseye_line (CmacsLibregnumRenderCtx *r, gboolean persistent,
                                double x0, double y0, double z0,
                                double x1, double y1, double z1,
                                guint32 rgba, float width, float fade,
                                CmacsGnuseyeLineKind kind);

/* ── Globe <-> weather (cmacs-gnuseye-overlay-render.c) ─────────────── */

/* The weather map changed: T (premultiplied equirect RGBA) is to be drawn
 * at ALPHA, or not at all when T is NULL. */
extern void cmacs_gnuseye_globe_set_weather (CmacsLibregnumRenderCtx *r,
                                             CmacsGnuseyeTex *t, float alpha);

#endif /* HAVE_CMACS_GNUSEYE */
#endif /* CMACS_GNUSEYE_RENDER_INTERNAL_H */
