/* cmacs-lrgterm.h --- output_lrg: independent libregnum/raylib display backend.

Copyright (C) 2026 Zach Podbielniak

This file is part of cmacs, a fork of GNU Emacs.

SPDX-License-Identifier: AGPL-3.0-or-later

Shared header for the output_lrg backend.  Defines the per-display and
per-frame state structs and the FRAME_LRG_* accessors used by the lrgterm
backend sources.

This header is ALSO pulled into every Emacs core translation unit via the
TERM_HEADER (gtkutil.h includes it after pgtkterm.h when
HAVE_CMACS_LRGTERM), so that the shared redisplay macros FRAME_FONT,
FRAME_FONTSET, FRAME_BASELINE_OFFSET and MOUSE_HL_INFO -- which upstream
hardwires to a single window-system backend -- can be redefined to DISPATCH
between pgtk and lrg on FRAME_LRG_P.  Those four macros all yield
backend-agnostic types (struct font *, int, Mouse_HLInfo *), so a ternary
dispatch type-checks.

To stay light enough for that wide inclusion, this header does NOT include
the libregnum or graylib umbrella headers; it forward-declares the few Lrg
and Grl types it references as opaque pointers.  The .c sources include
libregnum.h for the real definitions (duplicate identical typedefs are
permitted by GNU C).  */

#ifndef CMACS_LRGTERM_H
#define CMACS_LRGTERM_H

#include "dispextern.h"
#include "frame.h"
#include "character.h"
#include "font.h"
#include "termhooks.h"

#ifdef HAVE_CMACS_LRGTERM

/* lrg coexists with pgtk in a single build.  Emacs's shared redisplay code is
   compiled with FRAME_DISPLAY_INFO typed for the one window-system backend
   (pgtk here), and reads many fields through it (resx/resy via FRAME_RES_X/Y,
   n_planes, n_fonts, bitmaps, name_list_element, rdb, mouse_highlight, ...).
   To make those reads correct for lrg frames WITHOUT a fragile hand-mirrored
   shadow struct, we embed a real `struct pgtk_display_info' as the first
   member of lrg_display_info and point FRAME_DISPLAY_INFO at it (below).  */
#ifdef HAVE_PGTK
#include "pgtkterm.h"
#endif

/* Opaque forward declarations -- real definitions come from <libregnum.h>
   / <graylib.h> in the .c sources.  */
typedef struct _LrgFrameSurface LrgFrameSurface;
typedef struct _Lrg2DSurface    Lrg2DSurface;
typedef struct _LrgGlyphAtlas   LrgGlyphAtlas;
typedef struct _LrgGlyphKey     LrgGlyphKey;
typedef struct _LrgGlyphMetrics LrgGlyphMetrics;
typedef struct _GrlWindow       GrlWindow;
/* Matches cairo's own typedef; identical so it coexists where cairo.h is also
   included.  Only used through pointers here (lrg_font_bake).  */
typedef struct _cairo_scaled_font cairo_scaled_font_t;

/* Per-display state (one per opened display connection / OS window set).  */
struct lrg_display_info
{
  /* MUST be first: a layout-correct pgtk_display_info for the generic
     FRAME_DISPLAY_INFO path.  lrg uses pgtk.{terminal,name_list_element,resx,
     resy,reference_count,smallest_*,mouse_highlight,x_focus_frame,...}; the
     GTK-specific members stay NULL (only pgtk*.c touches those, and it never
     runs for output_lrg frames).  Its name_list_element is GC-marked by
     mark_lrgterm.  */
  struct pgtk_display_info pgtk;

  /* GPU glyph cache shared by all frames on this display.  */
  LrgGlyphAtlas *glyph_atlas;

  /* Self-pipe read fd registered with add_keyboard_wait_descriptor so pselect
     wakes when the input thread has events (Phase 4).  */
  int connection;

  /* Chain of all lrg_display_info structures.  */
  struct lrg_display_info *next;
};

extern struct lrg_display_info *lrg_display_list;
extern void mark_lrgterm (void);

/* Per-frame state.  */
struct lrg_output
{
  /* The first members, up to bottom_left_corner_cursor, are those of struct
     pgtk_output in the same order: xdisp.c reads the pointer shapes with
     FRAME_OUTPUT_DATA, which is output_data.pgtk for an lrg frame too.  The
     asserts below keep the two alike.  */

  /* Colors (24-bit packed 0xRRGGBB).  */
  unsigned long foreground_color;
  unsigned long background_color;
  void *unused_toolbar;
  guint32 unused_last_user_time;

  /* Pointer shapes: a GrlMouseCursor plus one, so that none is No_Cursor;
     never a pointer.  See lrg_init_frame_cursors.  */
  Emacs_Cursor current_cursor;
  Emacs_Cursor text_cursor;
  Emacs_Cursor nontext_cursor;
  Emacs_Cursor modeline_cursor;
  Emacs_Cursor hand_cursor;
  Emacs_Cursor hourglass_cursor;
  Emacs_Cursor horizontal_drag_cursor;
  Emacs_Cursor vertical_drag_cursor;
  Emacs_Cursor left_edge_cursor;
  Emacs_Cursor top_left_corner_cursor;
  Emacs_Cursor top_edge_cursor;
  Emacs_Cursor top_right_corner_cursor;
  Emacs_Cursor right_edge_cursor;
  Emacs_Cursor bottom_right_corner_cursor;
  Emacs_Cursor bottom_edge_cursor;
  Emacs_Cursor bottom_left_corner_cursor;

  unsigned long cursor_color;
  unsigned long cursor_foreground_color;
  unsigned long mouse_color;
  unsigned long border_pixel;

  /* Font / fontset (read by the dispatched FRAME_FONT/FONTSET macros).  */
  struct font *font;
  int baseline_offset;
  int fontset;

  /* Backlink to the display.  */
  struct lrg_display_info *display_info;

  /* The libregnum surface that owns this frame's OS window + GL context.
     Concrete type is Lrg2DSurface (LRG_RENDER_MODE_2D) today; held as the
     abstract base so 3D/VR subclasses drop in unchanged.  */
  LrgFrameSurface *surface;

  /* Render mode selected for this frame (0 = 2d).  */
  int render_mode;

  int has_been_visible;
  int focus_state;

  /* Relief GCs/colors for 3D box faces.  */
  struct
  {
    Emacs_GC xgcv;
    unsigned long pixel;
  } black_relief, white_relief;
  unsigned long relief_background;
  bool_bf relief_background_valid_p : 1;

  int internal_border_width;
};

#ifdef HAVE_PGTK
#define LRG_OUTPUT_MATCHES_PGTK(member) \
  static_assert (offsetof (struct lrg_output, member) \
                 == offsetof (struct pgtk_output, member))
LRG_OUTPUT_MATCHES_PGTK (foreground_color);
LRG_OUTPUT_MATCHES_PGTK (background_color);
LRG_OUTPUT_MATCHES_PGTK (current_cursor);
LRG_OUTPUT_MATCHES_PGTK (text_cursor);
LRG_OUTPUT_MATCHES_PGTK (nontext_cursor);
LRG_OUTPUT_MATCHES_PGTK (modeline_cursor);
LRG_OUTPUT_MATCHES_PGTK (hand_cursor);
LRG_OUTPUT_MATCHES_PGTK (hourglass_cursor);
LRG_OUTPUT_MATCHES_PGTK (horizontal_drag_cursor);
LRG_OUTPUT_MATCHES_PGTK (vertical_drag_cursor);
LRG_OUTPUT_MATCHES_PGTK (left_edge_cursor);
LRG_OUTPUT_MATCHES_PGTK (top_left_corner_cursor);
LRG_OUTPUT_MATCHES_PGTK (top_edge_cursor);
LRG_OUTPUT_MATCHES_PGTK (top_right_corner_cursor);
LRG_OUTPUT_MATCHES_PGTK (right_edge_cursor);
LRG_OUTPUT_MATCHES_PGTK (bottom_right_corner_cursor);
LRG_OUTPUT_MATCHES_PGTK (bottom_edge_cursor);
LRG_OUTPUT_MATCHES_PGTK (bottom_left_corner_cursor);
#endif

/* lrg-specific frame accessors (distinct names so they never collide with
   pgtk's FRAME_X_OUTPUT / FRAME_DISPLAY_INFO from pgtkterm.h).  */
#define FRAME_LRG_OUTPUT(f)        ((f)->output_data.lrg)
#define FRAME_LRG_DISPLAY_INFO(f)  (FRAME_LRG_OUTPUT (f)->display_info)
#define FRAME_LRG_SURFACE(f)       (FRAME_LRG_OUTPUT (f)->surface)
#define FRAME_LRG_FOREGROUND_COLOR(f) (FRAME_LRG_OUTPUT (f)->foreground_color)
#define FRAME_LRG_BACKGROUND_COLOR(f) (FRAME_LRG_OUTPUT (f)->background_color)
#define FRAME_LRG_CURSOR_COLOR(f)  (FRAME_LRG_OUTPUT (f)->cursor_color)

/* --- Shared-macro dispatch (pgtk vs lrg) ---------------------------------
   These four are defined by pgtkterm.h / frame.h for the single upstream
   backend.  Redefine them to pick the right union member at runtime.  Every
   branch yields the same type, so the ternary type-checks.  Valid because
   struct lrg_output / lrg_display_info are fully defined above and this
   header is included (via gtkutil.h) wherever the macros are evaluated.  */

/* The `*(cond ? &a : &b)' form keeps these usable as lvalues (pgtk code
   assigns to FRAME_FONT/FONTSET/BASELINE_OFFSET); a bare ?: is not an
   lvalue in C.  */
#undef FRAME_FONT
#define FRAME_FONT(f) \
  (*(FRAME_LRG_P (f) ? &(f)->output_data.lrg->font \
                     : &(f)->output_data.pgtk->font))

#undef FRAME_FONTSET
#define FRAME_FONTSET(f) \
  (*(FRAME_LRG_P (f) ? &(f)->output_data.lrg->fontset \
                     : &(f)->output_data.pgtk->fontset))

#undef FRAME_BASELINE_OFFSET
#define FRAME_BASELINE_OFFSET(f) \
  (*(FRAME_LRG_P (f) ? &(f)->output_data.lrg->baseline_offset \
                     : &(f)->output_data.pgtk->baseline_offset))

/* FRAME_DISPLAY_INFO: for an lrg frame yield the embedded pgtk_display_info
   (layout-correct); otherwise the pgtk display_info.  Both branches are
   struct pgtk_display_info *, so it type-checks, and all generic
   FRAME_DISPLAY_INFO->field reads (incl. FRAME_RES_X/Y and MOUSE_HL_INFO,
   which build on it) work for lrg frames too.  Kept an lvalue because pgtk
   code assigns FRAME_DISPLAY_INFO(f) = dpyinfo; the lrg branch reinterprets
   the lrg_display_info* as pgtk_display_info* -- valid because pgtk is its
   first member, so the addresses coincide.  */
#undef FRAME_DISPLAY_INFO
#define FRAME_DISPLAY_INFO(f) \
  (*(FRAME_LRG_P (f) \
     ? (struct pgtk_display_info **) &(f)->output_data.lrg->display_info \
     : &(f)->output_data.pgtk->display_info))

/* --- entry points (cmacs-lrgterm.c / lrgfns.c / lrgfont.c) -------------- */
extern struct terminal *lrg_create_terminal (struct lrg_display_info *);
extern struct lrg_display_info *lrg_term_init (Lisp_Object display_name,
                                               char *resource_name);
extern void lrg_delete_terminal (struct terminal *);
extern void lrg_default_font_parameter (struct frame *, Lisp_Object);
extern void lrg_free_frame_resources (struct frame *);
extern struct lrg_display_info *check_lrg_display_info (Lisp_Object);
extern double lrg_frame_scale_factor (struct frame *);

/* TRUE when an output_lrg frame is live (cmacs-lrgterm.c).  cmacs-libregnum
   links this weakly to reuse the lrg raylib/GL context instead of opening a
   second window.  */
extern bool cmacs_lrgterm_active_p (void);

/* Present the active lrg frame immediately (re-expose + blit libregnum FBOs).
   cmacs-libregnum links this weakly so a camera drag/zoom (which re-renders a
   view's FBO without changing text, hence triggers no Emacs redisplay) is
   shown at once rather than only on the next redisplay.  */
extern void cmacs_lrgterm_present_now (void);

/* Surface/window lifecycle (cmacs-lrgwindow.c).  */
extern GrlWindow *lrg_window_create (struct frame *, int, int, const char *);
extern GrlWindow *lrg_window_of_frame (struct frame *);
extern void lrg_window_begin (struct frame *);
extern void lrg_window_end (struct frame *);
extern void lrg_window_destroy (struct frame *);

/* What the window library does not do for us (cmacs-lrgwindow.c).  */
extern void lrg_init_frame_cursors (struct frame *);
extern void lrg_show_pointer (Emacs_Cursor);
extern void lrg_show_default_pointer (void);
extern void lrg_window_make_current (void);
extern void lrg_window_sync_scale (void);
extern void lrg_window_unscale (int *width, int *height);
extern int lrg_window_input_tick (struct frame *, struct input_event *,
                                  bool allowed);
extern void lrg_input_method_reset (void);
extern int lrg_take_chord_char (int key, bool shift, bool named);
extern void lrg_forget_chord_chars (void);
extern void lrg_push_chord_char (int c);
extern bool lrg_pick_frame_xy (struct frame *, int, int, int *, int *);
extern void syms_of_cmacs_lrgwindow (void);

/* Font driver registration + glyph blit (lrgfont.c).  */
extern void lrg_register_font_drivers (struct frame *);
extern LrgGlyphAtlas *lrg_frame_glyph_atlas (struct frame *);
extern int lrg_font_draw_glyph_string (struct glyph_string *s, int from,
                                       int to, int x, int y,
                                       bool with_background);
/* Rasterise one glyph into the atlas (used by the in-engine popup menu to
   render label text through the same path as buffer glyphs).  */
extern LrgGlyphMetrics *lrg_font_bake (LrgGlyphAtlas *atlas,
                                       cairo_scaled_font_t *scaled,
                                       unsigned code, const LrgGlyphKey *key);
/* The glyph-atlas font id of SCALED: a serial unique for the life of the
   process, never an address (see lrgfont.c).  */
extern guint64 lrg_font_atlas_id (cairo_scaled_font_t *scaled);

/* lrg_requested_render_mode is declared in lisp.h (reachable from core).  */

/* 6DOF camera motion on a 3D lrg frame (cmacs-spacemouse).  */
extern bool cmacs_lrgterm_spacemouse_motion (struct frame *, const float *,
                                             const float *, float);

/* Event plumbing shared with cmacs-lrgvr.c (cmacs-lrgterm.c).  */
extern int cmacs_lrgterm_store_event (struct frame *, struct input_event *,
                                      struct input_event *);
extern Time cmacs_lrgterm_now_ms (void);
extern bool cmacs_lrgterm_workspace_key_p (guint64 key);
extern bool cmacs_lrgterm_select_workspace_panel (guint64 key);
/* Offer a pointer event at frame pixel (FX, FY) to an embedded view -- a
   libregnum 3D buffer (gnuseye's globe orbits on a drag), then a gsurf-lrg
   page -- as the desktop mouse path does.  True when it took it, and the
   caller sends Emacs nothing.  BUTTON is X11-numbered (1 left, 3 right).  */
extern bool cmacs_lrgterm_offer_button (struct frame *, int button,
                                        bool press, int fx, int fy);
extern bool cmacs_lrgterm_offer_motion (struct frame *, int fx, int fy);
extern bool cmacs_lrgterm_offer_scroll (struct frame *, double dx,
                                        double dy, int fx, int fy);

#ifdef HAVE_CMACS_LRGVR
/* VR presentation of a 3D lrg frame (cmacs-lrgvr.c).  */
extern bool cmacs_lrgvr_attach (struct frame *, char **);
extern void cmacs_lrgvr_detach (void);
extern bool cmacs_lrgvr_active_p (void);
extern int cmacs_lrgvr_tick (struct frame *, struct input_event *);
extern bool cmacs_lrgvr_mouse_position (struct frame *, int *, int *);
extern bool cmacs_lrgvr_focused_p (void);
extern void cmacs_lrgvr_set_modal (bool);
extern bool cmacs_lrgvr_spacemouse_motion (const float *, const float *, float);
extern void syms_of_cmacs_lrgvr (void);

/* Physical keyboards read from evdev while the window is hidden
   (cmacs-lrgvr-kbd.c).  */
extern void cmacs_lrgvr_kbd_start (void);
extern void cmacs_lrgvr_kbd_stop (void);
extern int cmacs_lrgvr_kbd_read (struct frame *, struct input_event *,
                                 bool focused);
extern void cmacs_lrgvr_kbd_set_grab (bool);
extern int cmacs_lrgvr_kbd_count (void);
#endif

#endif /* HAVE_CMACS_LRGTERM */
#endif /* CMACS_LRGTERM_H */
