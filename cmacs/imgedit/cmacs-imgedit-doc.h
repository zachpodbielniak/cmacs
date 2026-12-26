/* cmacs-imgedit-doc.h --- C-only image-document bridge API.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Plain-C wrapper around libregnum's LrgImageDocument / LrgImageLayer +
 * LrgImageCanvas drawing.  Like cmacs-libregnum-render.h, this header pulls
 * in NO libregnum / graylib / raylib types, so cmacs-internal sources (which
 * define a conflicting `Color' typedef) can include it freely.  The
 * implementation (cmacs-imgedit-doc.c) is the only imgedit TU that includes
 * <libregnum.h>. */

#ifndef CMACS_IMGEDIT_DOC_H
#define CMACS_IMGEDIT_DOC_H

#include <config.h>

#ifdef HAVE_CMACS_IMGEDIT

#include <glib.h>

/* Opaque handle wrapping an LrgImageDocument (+ scratch canvas). */
typedef struct CmacsImgeditDoc CmacsImgeditDoc;

/* Lifecycle. */
/* The largest canvas or layer, in pixels (16384 x 16384, 1 GiB). */
#define CMACS_IMGEDIT_MAX_PIXELS ((gint64) 1 << 28)
extern gboolean cmacs_imgedit_size_ok (gint64 w, gint64 h);

extern CmacsImgeditDoc *cmacs_imgedit_doc_new (int w, int h);
extern CmacsImgeditDoc *cmacs_imgedit_doc_new_from_file (const char *path,
                                                         char **error_msg);
extern void cmacs_imgedit_doc_free (CmacsImgeditDoc *d);

extern int cmacs_imgedit_doc_width  (CmacsImgeditDoc *d);
extern int cmacs_imgedit_doc_height (CmacsImgeditDoc *d);

/* Layers (index 0 == bottom). */
extern guint cmacs_imgedit_doc_n_layers (CmacsImgeditDoc *d);
extern guint cmacs_imgedit_doc_add_layer (CmacsImgeditDoc *d, const char *name);
extern gint  cmacs_imgedit_doc_add_layer_from_file (CmacsImgeditDoc *d,
                                                    const char *path,
                                                    const char *name,
                                                    char **error_msg);
/* Add a layer from raw RGBA8 pixels (paste / screenshot).  Returns index. */
extern gint  cmacs_imgedit_doc_add_layer_rgba (CmacsImgeditDoc *d,
                                               int w, int h,
                                               const guint8 *rgba, gsize n,
                                               const char *name);
extern gboolean cmacs_imgedit_doc_remove_layer (CmacsImgeditDoc *d, guint idx);
extern gboolean cmacs_imgedit_doc_move_layer (CmacsImgeditDoc *d,
                                              guint from, guint to);
extern gint  cmacs_imgedit_doc_duplicate_layer (CmacsImgeditDoc *d, guint idx);

extern guint cmacs_imgedit_doc_active (CmacsImgeditDoc *d);
extern void  cmacs_imgedit_doc_set_active (CmacsImgeditDoc *d, guint idx);

/* PATH/NAME borrowed; valid until the next layer mutation. */
extern const char *cmacs_imgedit_doc_layer_name (CmacsImgeditDoc *d, guint idx);
extern void   cmacs_imgedit_doc_set_layer_name (CmacsImgeditDoc *d, guint idx,
                                                const char *name);
extern double cmacs_imgedit_doc_layer_opacity (CmacsImgeditDoc *d, guint idx);
extern void   cmacs_imgedit_doc_set_layer_opacity (CmacsImgeditDoc *d,
                                                   guint idx, double o);
/* Blend mode: 0 replace, 1 over, 2 add, 3 multiply, 4 subtract
 * (GrlImageBlendMode), then LrgImageLayerBlend: 5 screen, 6 overlay, 7 soft
 * light, 8 color dodge, 9 color burn, 10 darken, 11 lighten, 12 hard light,
 * 13 difference, 14 exclusion, 15 divide, 16 hue, 17 saturation, 18 color,
 * 19 luminosity. */
#define CMACS_IMGEDIT_BLEND_LAST 19
extern gint   cmacs_imgedit_doc_layer_blend (CmacsImgeditDoc *d, guint idx);
extern void   cmacs_imgedit_doc_set_layer_blend (CmacsImgeditDoc *d, guint idx,
                                                 gint mode);
extern gboolean cmacs_imgedit_doc_layer_visible (CmacsImgeditDoc *d, guint idx);
extern gboolean cmacs_imgedit_doc_layer_locked (CmacsImgeditDoc *d, guint idx);
extern void cmacs_imgedit_doc_set_layer_locked (CmacsImgeditDoc *d, guint idx,
                                                gboolean v);
extern void   cmacs_imgedit_doc_set_layer_visible (CmacsImgeditDoc *d,
                                                   guint idx, gboolean v);
extern void   cmacs_imgedit_doc_layer_offset (CmacsImgeditDoc *d, guint idx,
                                              int *x, int *y);
extern void   cmacs_imgedit_doc_set_layer_offset (CmacsImgeditDoc *d, guint idx,
                                                  int x, int y);

/* Editing on the ACTIVE layer.  Colours are RGBA bytes 0..255.  All set the
 * document dirty.  Callers should cmacs_imgedit_doc_push_undo() first if the
 * op should be undoable. */
extern void cmacs_imgedit_doc_fill (CmacsImgeditDoc *d,
                                    guint8 r, guint8 g, guint8 b, guint8 a);
extern void cmacs_imgedit_doc_set_pixel (CmacsImgeditDoc *d, int x, int y,
                                         guint8 r, guint8 g, guint8 b,
                                         guint8 a);
/* Set the current draw colour used by the shape tools (line/rect/circle). */
extern void cmacs_imgedit_doc_set_color (CmacsImgeditDoc *d,
                                         guint8 r, guint8 g, guint8 b,
                                         guint8 a);
extern void cmacs_imgedit_doc_draw_line (CmacsImgeditDoc *d,
                                         int x1, int y1, int x2, int y2,
                                         int thickness);
extern void cmacs_imgedit_doc_draw_rect (CmacsImgeditDoc *d,
                                         int x, int y, int w, int h,
                                         gboolean filled, int thickness);
extern void cmacs_imgedit_doc_draw_circle (CmacsImgeditDoc *d,
                                           int cx, int cy, int radius,
                                           gboolean filled, int thickness);
/* Annotation shapes: arrow (shaft + filled head), ellipse, text.
   Text renders with the embedded bitmap-font fallback when headless. */
extern void cmacs_imgedit_doc_draw_arrow (CmacsImgeditDoc *d,
                                          int x1, int y1, int x2, int y2,
                                          int thickness);
extern void cmacs_imgedit_doc_draw_ellipse (CmacsImgeditDoc *d,
                                            int cx, int cy, int rx, int ry,
                                            gboolean filled, int thickness);
extern void cmacs_imgedit_doc_draw_text (CmacsImgeditDoc *d, int x, int y,
                                         const char *text, int size);
/* Whole-document flip (all layers, dimension-preserving). */
extern void cmacs_imgedit_doc_flip (CmacsImgeditDoc *d, gboolean horizontal);
/* Active-layer colour adjustments. */
extern void cmacs_imgedit_doc_brightness (CmacsImgeditDoc *d, int amount);
extern void cmacs_imgedit_doc_contrast (CmacsImgeditDoc *d, double amount);
extern void cmacs_imgedit_doc_invert (CmacsImgeditDoc *d);
extern void cmacs_imgedit_doc_grayscale (CmacsImgeditDoc *d);
extern void cmacs_imgedit_doc_tint (CmacsImgeditDoc *d, guint8 r, guint8 g,
                                    guint8 b, guint8 a);
extern void cmacs_imgedit_doc_color_replace (CmacsImgeditDoc *d, guint8 fr,
                                             guint8 fg, guint8 fb, guint8 fa,
                                             guint8 tr, guint8 tg, guint8 tb,
                                             guint8 ta);
/* Whole-document geometric transforms. */
extern gboolean cmacs_imgedit_doc_resize (CmacsImgeditDoc *d, int w, int h,
                                      gboolean nearest);
extern gboolean cmacs_imgedit_doc_crop (CmacsImgeditDoc *d, int x, int y,
                                    int w, int h);
extern void cmacs_imgedit_doc_rotate (CmacsImgeditDoc *d, gboolean clockwise);
/* Active-layer gradient fill (linear axis, or radial from centre). */
extern void cmacs_imgedit_doc_gradient (CmacsImgeditDoc *d, gboolean radial,
                                        gboolean vertical,
                                        guint8 ar, guint8 ag, guint8 ab,
                                        guint8 aa, guint8 br, guint8 bg,
                                        guint8 bb, guint8 ba);
/* Sprite mode: slice the flattened doc into COLSxROWS frame layers. */
extern gboolean cmacs_imgedit_doc_slice_grid (CmacsImgeditDoc *d, int cols,
                                              int rows);
/* Onion-skin display (active solid + adjacent frames ghosted). */
extern void cmacs_imgedit_doc_onion_skin (CmacsImgeditDoc *d, gboolean on,
                                          double prev_op, double next_op);
/* Median-cut palette into OUT_RGB (3 bytes/entry); returns colour count. */
extern int cmacs_imgedit_doc_palette (CmacsImgeditDoc *d, int max_colors,
                                      guint8 *out_rgb);
/* Export the flattened doc as an indexed PNG quantized to MAX_COLORS. */
extern gboolean cmacs_imgedit_doc_export_indexed_png (CmacsImgeditDoc *d,
                                                      const char *path,
                                                      int max_colors,
                                                      char **error_msg);
/* 256-bin histogram of the flattened doc (CHANNEL: 0 luma,1 r,2 g,3 b). */
extern void cmacs_imgedit_doc_histogram (CmacsImgeditDoc *d, int channel,
                                         int *bins);
/* Selection (mask-based) + selection-constrained ops. */
extern void cmacs_imgedit_doc_select_none (CmacsImgeditDoc *d);
extern void cmacs_imgedit_doc_select_all (CmacsImgeditDoc *d);
extern void cmacs_imgedit_doc_select_rect (CmacsImgeditDoc *d, int x, int y,
                                           int w, int h);
extern void cmacs_imgedit_doc_select_wand (CmacsImgeditDoc *d, int x, int y,
                                           int tolerance);
extern void cmacs_imgedit_doc_select_invert (CmacsImgeditDoc *d);
extern gboolean cmacs_imgedit_doc_selection_bbox (CmacsImgeditDoc *d, int *x,
                                                  int *y, int *w, int *h);
extern void cmacs_imgedit_doc_selection_fill (CmacsImgeditDoc *d, guint8 r,
                                              guint8 g, guint8 b, guint8 a);
extern void cmacs_imgedit_doc_selection_crop (CmacsImgeditDoc *d);
/* Export the layer stack as an animated GIF (each layer = one frame). */
extern gboolean cmacs_imgedit_doc_export_gif (CmacsImgeditDoc *d,
                                              const char *path, int delay_cs,
                                              char **error_msg);
/* Vector paths (active layer). */
extern void cmacs_imgedit_doc_bezier (CmacsImgeditDoc *d, int x0, int y0,
                                      int x1, int y1, int x2, int y2,
                                      int x3, int y3, int thickness);
extern gboolean cmacs_imgedit_doc_import_svg (CmacsImgeditDoc *d,
                                              const char *path, double dpi,
                                              char **error_msg);
/* Active-layer filters. */
extern void cmacs_imgedit_doc_blur (CmacsImgeditDoc *d, int radius);
extern void cmacs_imgedit_doc_bloom (CmacsImgeditDoc *d, int threshold,
                                     int blur_radius, double intensity);
extern void cmacs_imgedit_doc_noise (CmacsImgeditDoc *d, double amplitude,
                                     double frequency, guint32 seed);
/* libregnum 0.14 additions.  Gaussian blur through the CPU post stack
   (SIGMA 0 = radius / 2); FALSE with *ERROR_MSG on failure. */
extern gboolean cmacs_imgedit_doc_gaussian_blur (CmacsImgeditDoc *d,
                                                 int radius, double sigma,
                                                 char **error_msg);
/* Whole-document resize through lrg_image_downsample: FILTER 0 box,
   1 Mitchell, 2 Lanczos-3. */
extern gboolean cmacs_imgedit_doc_resize_filtered (CmacsImgeditDoc *d, int w,
                                               int h, int filter);
/* KIND 0 value noise (as cmacs_imgedit_doc_noise), 1 simplex, 2 fBm. */
extern void cmacs_imgedit_doc_noise_ex (CmacsImgeditDoc *d, int kind,
                                        double amplitude, double frequency,
                                        guint32 seed, int octaves);
/* Anti-aliased (SDF) rect / circle / ellipse; off by default. */
extern void cmacs_imgedit_doc_set_antialias (CmacsImgeditDoc *d,
                                             gboolean on);
extern gboolean cmacs_imgedit_doc_antialias (CmacsImgeditDoc *d);
/* Rounded rectangle X Y W H with corner RADIUS (always anti-aliased). */
extern void cmacs_imgedit_doc_draw_rounded_rect (CmacsImgeditDoc *d, int x,
                                                 int y, int w, int h,
                                                 int radius, gboolean filled,
                                                 int thickness);
/* Pixel-buffer filters (active layer). */
extern void cmacs_imgedit_doc_threshold (CmacsImgeditDoc *d, int level);
extern void cmacs_imgedit_doc_posterize (CmacsImgeditDoc *d, int levels);
extern void cmacs_imgedit_doc_pixelate (CmacsImgeditDoc *d, int size);
extern void cmacs_imgedit_doc_sharpen (CmacsImgeditDoc *d);
extern void cmacs_imgedit_doc_edge_detect (CmacsImgeditDoc *d);
extern void cmacs_imgedit_doc_emboss (CmacsImgeditDoc *d);
extern void cmacs_imgedit_doc_saturation (CmacsImgeditDoc *d, double factor);

extern void cmacs_imgedit_doc_flood_fill (CmacsImgeditDoc *d, int x, int y,
                                          guint8 r, guint8 g, guint8 b,
                                          guint8 a, int tolerance);

/* Read the flattened (composited) pixel at (X,Y).  FALSE if out of bounds. */
extern gboolean cmacs_imgedit_doc_get_pixel (CmacsImgeditDoc *d, int x, int y,
                                             guint8 *r, guint8 *g, guint8 *b,
                                             guint8 *a);

/* Whether a layer with a blend mode shows over transparency, as in
 * Photoshop and Aseprite, instead of only changing what is below it. */
extern void cmacs_imgedit_doc_set_blend_over_clear (CmacsImgeditDoc *d,
                                                    gboolean on);
extern gboolean cmacs_imgedit_doc_blend_over_clear (CmacsImgeditDoc *d);

/* Set the per-layer blend mode + opacity scratch state used by drawing. */
extern void cmacs_imgedit_doc_set_draw_blend (CmacsImgeditDoc *d, gint mode);

/* Undo / redo.  A step is a snapshot of the active layer or of the whole
 * document (canvas size, all layers, their order and settings).  BUDGET is
 * how many bytes the steps may take together. */
extern void     cmacs_imgedit_doc_push_undo (CmacsImgeditDoc *d,
                                             gsize budget);
extern void     cmacs_imgedit_doc_push_document_undo (CmacsImgeditDoc *d,
                                                      gsize budget);
extern guint    cmacs_imgedit_doc_undo_limit (CmacsImgeditDoc *d);
extern gboolean cmacs_imgedit_doc_undo (CmacsImgeditDoc *d);
extern gboolean cmacs_imgedit_doc_redo (CmacsImgeditDoc *d);
extern gboolean cmacs_imgedit_doc_can_undo (CmacsImgeditDoc *d);
extern gboolean cmacs_imgedit_doc_can_redo (CmacsImgeditDoc *d);

/* I/O. */
extern gboolean cmacs_imgedit_doc_export (CmacsImgeditDoc *d, const char *path,
                                          char **error_msg);
/* Flatten + encode to PNG bytes (g_malloc'd; caller g_free's).  NULL on err. */
extern guint8  *cmacs_imgedit_doc_export_png_bytes (CmacsImgeditDoc *d,
                                                   gboolean as_shown,
                                                   gsize *out_n);

/* Borrowed pointer to the flattened RGBA8 buffer (w*h*4); for GPU upload by
 * the viewport.  Valid until the next edit/flatten. */
extern const guint8 *cmacs_imgedit_doc_flatten_pixels (CmacsImgeditDoc *d,
                                                       int *w, int *h);

/* Borrowed LrgImageDocument* (as void*) for the render bridge image mode. */
extern void *cmacs_imgedit_doc_document (CmacsImgeditDoc *d);

#endif /* HAVE_CMACS_IMGEDIT */
#endif /* CMACS_IMGEDIT_DOC_H */
