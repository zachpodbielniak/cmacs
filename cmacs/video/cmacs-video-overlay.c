/* cmacs-video-overlay.c --- Cairo paint hook for embedded video.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Two passes per frame:
 *
 *  1. Per-frame standalone list: streams anchored to FRAME at a fixed
 *     rect via cmacs-video-attach-frame.  Used by cmacs-video-mode
 *     buffers where the whole window body is the video surface.
 *
 *  2. Per-window walk: for each leaf window of FRAME, read the
 *     buffer-local `cmacs-video--streams' list.  Each entry is
 *     (HANDLE :marker M :w W :h H).  Look up the stream handle, ask
 *     `pos_visible_p' for the marker's pixel coords, translate to
 *     frame-absolute, then blit the front buffer.
 *
 * pgtk-only: bails out cleanly on non-pgtk frames so cmacs builds
 * without --with-pgtk still link.
 */

#include <config.h>

#ifdef HAVE_CMACS_VIDEO

#include "cmacs-video-overlay.h"
#include "cmacs-video-registry.h"
#include "cmacs-video-stream.h"
#include "cmacs-eval-dispatch.h"

#include "lisp.h"
#include "frame.h"
#include "buffer.h"
#include "window.h"

#ifdef HAVE_PGTK
#include "pgtkterm.h"
#include <cairo.h>

/* ---------------- Symbol cache ---------------- */

static Lisp_Object Qcmacs_video__streams;
static Lisp_Object QCmarker, QCw, QCh;

void
cmacs_video_overlay_init_symbols (void)
{
  Qcmacs_video__streams = intern_c_string ("cmacs-video--streams");
  QCmarker              = intern_c_string (":marker");
  QCw                   = intern_c_string (":w");
  QCh                   = intern_c_string (":h");
  staticpro (&Qcmacs_video__streams);
  staticpro (&QCmarker);
  staticpro (&QCw);
  staticpro (&QCh);
}

/* find_symbol_value-style safe read: returns Qunbound if VAR is not
 * yet defvar'd (paint hook runs even before cmacs-video.el loads). */
static Lisp_Object
cmacs_video__safe_blv (Lisp_Object var, Lisp_Object buffer)
{
  if (NILP (Fboundp (var)))
    return Qunbound;
  return buffer_local_value (var, buffer);
}

/* Paint one stream at frame-absolute (px, py) with size (pw, ph). */
static void
cmacs_video__paint_one (cairo_t *cr, CmacsVideoStream *s,
                        int px, int py, int pw, int ph)
{
  if (!s || pw <= 0 || ph <= 0)
    return;
  g_mutex_lock (&s->frame_mtx);
  cairo_surface_t *front = cmacs_video_stream_peek_front_locked (s);
  int fw = s->frame_w, fh = s->frame_h;
  if (front && fw > 0 && fh > 0)
    {
      cairo_save (cr);
      cairo_translate (cr, px, py);
      cairo_scale    (cr, (double)pw / fw, (double)ph / fh);
      cairo_set_source_surface (cr, front, 0, 0);
      /* Use NEAREST when upscaling > 2x for less blur; BILINEAR
       * default is fine for typical 1:1 or slight scale.  Cairo's
       * default already does bilinear for source. */
      cairo_paint (cr);
      cairo_restore (cr);
    }
  g_mutex_unlock (&s->frame_mtx);
}

/* ---------------- Standalone pass ---------------- */

static void
cmacs_video__paint_standalone (struct frame *f, cairo_t *cr)
{
  GSList *streams = cmacs_video_registry_frame_streams (f);
  for (GSList *l = streams; l; l = l->next)
    {
      CmacsVideoStream *s = l->data;
      if (!s || s->state == CMACS_VIDEO_STATE_CLOSED)
        continue;
      if (s->standalone_frame != f)
        continue;
      cmacs_video__paint_one (cr, s,
                              s->standalone_x, s->standalone_y,
                              s->standalone_w, s->standalone_h);
    }
  g_slist_free (streams);
}

/* ---------------- Window-walk (buffer-anchored) pass ---------------- */

static void
cmacs_video__paint_window (struct frame *f, struct window *w, cairo_t *cr)
{
  if (!WINDOW_LEAF_P (w))
    return;
  Lisp_Object buffer = w->contents;
  if (!BUFFERP (buffer))
    return;

  Lisp_Object streams_var = cmacs_video__safe_blv (Qcmacs_video__streams,
                                                   buffer);
  if (BASE_EQ (streams_var, Qunbound) || NILP (streams_var))
    return;

  int text_area_left = window_box_left (w, TEXT_AREA);
  int text_area_top  = WINDOW_TOP_EDGE_Y (w);
  int box_x, box_y, box_w, box_h;

  /* Clip to the text area: a stream scrolled partly out of the window
   * must not cover the mode line, the header line or the fringes. */
  window_box (w, TEXT_AREA, &box_x, &box_y, &box_w, &box_h);
  if (box_w <= 0 || box_h <= 0)
    return;
  cairo_save (cr);
  cairo_rectangle (cr, box_x, box_y, box_w, box_h);
  cairo_clip (cr);

  Lisp_Object tail;
  for (tail = streams_var; CONSP (tail); tail = XCDR (tail))
    {
      Lisp_Object entry = XCAR (tail);
      if (!CONSP (entry))
        continue;
      Lisp_Object hval  = XCAR (entry);
      Lisp_Object props = XCDR (entry);
      Lisp_Object mval = plist_get (props, QCmarker);
      Lisp_Object wval = plist_get (props, QCw);
      Lisp_Object hpx  = plist_get (props, QCh);

      if (!FIXNUMP (hval) || !MARKERP (mval)
          || XMARKER (mval)->buffer != XBUFFER (buffer))
        continue;
      EMACS_INT handle = XFIXNUM (hval);
      CmacsVideoStream *s = cmacs_video_registry_lookup ((uint64_t) handle);
      if (!s || s->state == CMACS_VIDEO_STATE_CLOSED)
        continue;

      /* Stream is buffer-anchored to a DIFFERENT buffer? skip. */
      {
        Lisp_Object anchor = cmacs_video_stream_anchor_buffer (s);
        if (BUFFERP (anchor) && !BASE_EQ (anchor, buffer))
          continue;
      }

      ptrdiff_t marker_pos = marker_position (mval);
      if (marker_pos < BUF_BEGV (XBUFFER (buffer))
          || marker_pos > BUF_ZV (XBUFFER (buffer)))
        continue;

      int x = 0, y = 0, rtop = 0, rbot = 0, rowh = 0, vpos = 0;
      bool visible = pos_visible_p (w, marker_pos,
                                    &x, &y, &rtop, &rbot, &rowh, &vpos);
      if (!visible)
        continue;

      int pw = INTEGERP (wval) ? (int) XFIXNUM (wval) : s->target_w;
      int ph = INTEGERP (hpx)  ? (int) XFIXNUM (hpx)  : s->target_h;

      /* pos_visible_p stops Y at the top of the text area and reports in
       * RTOP how much of the row is above it.  (When it reports a
       * negative Y instead, that already is the top of the row.)  Without
       * RTOP a partly scrolled video would sit still while its row moves. */
      int px = text_area_left + x;
      int py = text_area_top  + (y < 0 ? y : y - rtop);

      cmacs_video__paint_one (cr, s, px, py, pw, ph);
    }

  cairo_restore (cr);
}

static void
cmacs_video__walk (struct frame *f, struct window *w, cairo_t *cr)
{
  /* Leaf windows have siblings too: every window of a split does. */
  while (w)
    {
      if (WINDOW_LEAF_P (w))
        cmacs_video__paint_window (f, w, cr);
      else if (WINDOWP (w->contents))
        cmacs_video__walk (f, XWINDOW (w->contents), cr);
      w = NILP (w->next) ? NULL : XWINDOW (w->next);
    }
}

/* Whether some window of the tree at WINDOW shows BUFFER. */
static bool
cmacs_video__tree_shows (Lisp_Object window, Lisp_Object buffer)
{
  for (; WINDOWP (window); window = XWINDOW (window)->next)
    {
      Lisp_Object contents = XWINDOW (window)->contents;
      if (EQ (contents, buffer)
          || (WINDOWP (contents) && cmacs_video__tree_shows (contents, buffer)))
        return true;
    }
  return false;
}

/* Ask GTK for a draw event.  A new video frame changes no text, so
 * redisplay (force-window-update) would find nothing to do and never
 * reach the paint hook. */
static void
cmacs_video__queue_frame (struct frame *f)
{
  if (FRAME_LIVE_P (f) && FRAME_PGTK_P (f) && FRAME_GTK_WIDGET (f))
    gtk_widget_queue_draw (FRAME_GTK_WIDGET (f));
}

void
cmacs_video_overlay_queue_draw (Lisp_Object buffer, Lisp_Object frame)
{
  if (BUFFERP (buffer))
    {
      Lisp_Object tail, f;
      FOR_EACH_FRAME (tail, f)
        if (FRAME_LIVE_P (XFRAME (f))
            && cmacs_video__tree_shows (FRAME_ROOT_WINDOW (XFRAME (f)), buffer))
          cmacs_video__queue_frame (XFRAME (f));
    }
  if (FRAMEP (frame))
    cmacs_video__queue_frame (XFRAME (frame));
}

void
cmacs_video_overlay_paint (struct frame *f, cairo_t *cr)
{
  if (!f || !cr)
    return;
  if (!FRAME_PGTK_P (f))
    return;
  cmacs_video__paint_standalone (f, cr);
  Lisp_Object root = FRAME_ROOT_WINDOW (f);
  if (WINDOWP (root))
    cmacs_video__walk (f, XWINDOW (root), cr);
}

#else  /* HAVE_PGTK */

void
cmacs_video_overlay_init_symbols (void) {}

void
cmacs_video_overlay_paint (struct frame *f, cairo_t *cr)
{
  (void) f;
  (void) cr;
}

void
cmacs_video_overlay_queue_draw (Lisp_Object buffer, Lisp_Object frame)
{
  (void) frame;
  if (BUFFERP (buffer))
    cmacs_dispatch_safe_call1 (intern ("force-window-update"), buffer);
}

#endif /* HAVE_PGTK */

#endif /* HAVE_CMACS_VIDEO */
