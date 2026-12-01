/* cmacs-libregnum-guest.h --- something else that draws a libregnum view.
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * A view normally draws cmacs's own scene.  A GUEST draws it instead: a
 * few functions a subsystem outside cmacs/libregnum hands to the render
 * context, which then calls them at the right point of a frame.  It is
 * what keeps this directory from naming every subsystem that wants a
 * GL view of its own (the first is clawtilla's drawn office).
 *
 * Plain C and GLib: both halves of a TU split can include it. */

#ifndef CMACS_LIBREGNUM_GUEST_H
#define CMACS_LIBREGNUM_GUEST_H

#include <glib.h>

G_BEGIN_DECLS

typedef struct
{
  /* Once a frame, with the GL context current and NO texture mode
     entered.  Anything that renders into a target of its own, and every
     texture upload, belongs here: raylib's texture modes do not nest,
     and ending an inner one unbinds the view's framebuffer.  */
  void (*frame) (gpointer data, int width, int height);
  /* Inside the view framebuffer's bracket, already cleared.  */
  void (*draw) (gpointer data, int width, int height);
  /* Pointer input in view pixels; BUTTON is 0 left, 1 right, 2 middle.
     A press starts a grab, so its release always arrives.  */
  void (*pointer) (gpointer data, double x, double y, guint mods);
  void (*button) (gpointer data, int button, gboolean press,
                  double x, double y, guint mods);
  void (*wheel) (gpointer data, double dx, double dy);
  /* With the GL context current, so textures can be unloaded.  */
  void (*free) (gpointer data);
} CmacsLibregnumGuest;

struct CmacsLibregnumRenderCtx;

/* Let GUEST draw R from now on, with DATA.  Takes DATA; GUEST is static.
   Replaces and frees a guest already there.  NULL takes it out.  */
extern void cmacs_libregnum_render_ctx_guest_attach
  (struct CmacsLibregnumRenderCtx *r, const CmacsLibregnumGuest *guest,
   gpointer data);
/* R's guest and its data, or NULL.  */
extern const CmacsLibregnumGuest *cmacs_libregnum_render_ctx_guest
  (struct CmacsLibregnumRenderCtx *r, gpointer *data);

G_END_DECLS

#endif /* CMACS_LIBREGNUM_GUEST_H */
