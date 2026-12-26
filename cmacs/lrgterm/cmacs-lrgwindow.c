/* cmacs-lrgwindow.c --- output_lrg window/surface lifecycle.

Copyright (C) 2026 Zach Podbielniak

This file is part of cmacs, a fork of GNU Emacs.

SPDX-License-Identifier: AGPL-3.0-or-later

Thin bridge between an Emacs frame and the libregnum LrgFrameSurface that
owns its OS window + GL context.  Keeps the raylib/graylib specifics out of
the terminal/redisplay code, which talks only to the abstract surface vtable
(so 3D/VR surfaces drop in unchanged).

Also here is what the window library leaves to its program: the scale of the
framebuffer, pointer shapes, the characters of Ctrl and Alt chords, input
methods (LrgInputMethod) and the clipboard (LrgClipboardReader).  All of it
runs on Emacs's thread and none of it waits, but for a clipboard read, which
has a time limit.  */

#include <config.h>

#ifdef HAVE_CMACS_LRGTERM

#include <libregnum.h>

#include "lisp.h"
#include "blockinput.h"
#include "frame.h"
#include "buffer.h"
#include "window.h"
#include "keyboard.h"
#include "termhooks.h"
#include "coding.h"
#include "cmacs-lrgterm.h"

/* The few GLFW functions needed, declared as graylib does: raylib carries
   GLFW, and its headers are not ours to include.  */
typedef struct GLFWwindow GLFWwindow;
typedef void (*lrg_char_mods_fn) (GLFWwindow *, unsigned int, int);
extern GLFWwindow *glfwGetCurrentContext (void);
extern void glfwGetWindowSize (GLFWwindow *, int *, int *);
extern void glfwGetFramebufferSize (GLFWwindow *, int *, int *);
extern lrg_char_mods_fn glfwSetCharModsCallback (GLFWwindow *,
                                                 lrg_char_mods_fn);
extern int glfwGetPlatform (void);
extern void glfwMakeContextCurrent (GLFWwindow *);
extern void (*glfwGetProcAddress (const char *)) (void);
extern void *glfwGetEGLContext (GLFWwindow *);
extern void glfwPollEvents (void);
extern const char *GetKeyName (int);           /* raylib's */

extern void glfwSetInputMode (GLFWwindow *, int, int);

enum { LRG_GLFW_PLATFORM_WAYLAND = 0x00060003,
       LRG_GLFW_LOCK_KEY_MODS = 0x00033004 };

static void lrg_window_services_up (GrlWindow *);
static void lrg_window_services_down (void);

/* The window these serve while it is open, or NULL.  raylib may also have a
   window of cmacs-libregnum's under pgtk, which is not our business.  */
static GrlWindow *lrg_served_window;

/* zink (Mesa's GL on Vulkan) reorders buffer uploads ahead of the draws
   already recorded in the current pass.  raylib refills one vertex buffer
   several times a frame (every batch flush), so a reordered upload hands
   earlier draws a later batch's texture coordinates: each glyph quad
   samples some other glyph's atlas cell, and the text reads as a jumble
   of the first glyphs ever baked.  GL guarantees those uploads stay in
   order; this is a zink bug (seen on Mesa 26.2, Turnip / Adreno 750), and
   ZINK_DEBUG=noreorder turns the reordering off.  Applied whenever the
   GL driver will be zink -- --lrg=3dvr selects it, a user may too -- and
   before the context exists, which is when zink reads it.
   CMACS_LRG_ZINK_REORDER=1 keeps zink's default, to check a newer Mesa.  */
static void
lrg_zink_disable_reorder (void)
{
  const gchar *debug = g_getenv ("ZINK_DEBUG");
  g_auto (GStrv) flags = NULL;
  g_autofree gchar *both = NULL;

  if (g_strcmp0 (g_getenv ("MESA_LOADER_DRIVER_OVERRIDE"), "zink") != 0
      || g_getenv ("CMACS_LRG_ZINK_REORDER") != NULL)
    return;
  if (debug == NULL || *debug == '\0')
    {
      g_setenv ("ZINK_DEBUG", "noreorder", TRUE);
      return;
    }
  flags = g_strsplit (debug, ",", -1);
  if (g_strv_contains ((const gchar * const *) flags, "noreorder"))
    return;
  both = g_strconcat (debug, ",noreorder", NULL);
  g_setenv ("ZINK_DEBUG", both, TRUE);
}

/* Create the libregnum surface that backs frame F (size WIDTH x HEIGHT,
   window title TITLE).  Stores it on the frame's output.  Returns the
   GrlWindow, or NULL if raylib could not open a window.  */
GrlWindow *
lrg_window_create (struct frame *f, int width, int height, const char *title)
{
  LrgFrameSurface *surface;
  GrlWindow *win;

  eassert (FRAME_LRG_P (f));

  /* Create the window with a transparent framebuffer (a 32-bit ARGB X visual)
     so the `alpha-background' frame parameter can let the desktop show through
     the editor background.  This MUST precede the InitWindow() inside the
     surface constructor -- raylib applies config flags only at window-creation
     time.  It is harmless when transparency is unused: an opaque frame
     (alpha-background = 1.0, the default) clears and fills at full alpha, so
     every pixel ends up opaque.

     ALWAYS_RUN is critical, not cosmetic: lrg_read_socket (the Emacs
     read_socket_hook) calls grl_window_poll_events == raylib PollInputEvents,
     which on the GLFW backend calls the BLOCKING glfwWaitEvents() whenever the
     window is minimized and ALWAYS_RUN is unset (rcore_desktop_glfw.c).  In a
     daemon that parks the whole single-threaded Emacs in glfwWaitEvents() until
     an X11 event hits the minimized lrg window -- so a backgrounded --lrg frame
     hangs `emacsclient' (and all other clients).  ALWAYS_RUN keeps
     PollInputEvents on the non-blocking glfwPollEvents() path, so the
     read_socket_hook never blocks regardless of window state.

     INVARIANT: lrg_read_socket polls via grl_window_poll_events (raylib
     PollInputEvents) and runs on Emacs's single command-loop thread, so
     that poll MUST stay non-blocking.  PollInputEvents only blocks in
     glfwWaitEvents() when (eventWaiting) || (minimized && !always_run);
     ALWAYS_RUN clears the second term -- and lrgterm must therefore also
     never enable raylib event-waiting (grl_application_enable_event_waiting
     / EnableEventWaiting), which would re-block the daemon even with
     ALWAYS_RUN set.  */
  grl_window_set_config_flags (GRL_FLAG_WINDOW_TRANSPARENT
                               | GRL_FLAG_WINDOW_ALWAYS_RUN);

#ifdef HAVE_CMACS_LRGVR
  /* --lrg=3dvr on Mesa: use zink (GL on the Vulkan driver).  SteamVR's GL
     path synchronises with its Vulkan compositor through
     GL_NV_timeline_semaphore, which only zink (and NVIDIA's own driver)
     provide; with a native Mesa GL driver every frame is rejected ("GL
     timeline semaphore requested but no support") and the headset never
     shows the app.  Must happen before the first GL context exists, which
     is the surface constructor below.  MESA_LOADER_DRIVER_OVERRIDE set by
     the user wins; CMACS_LRG_VR_NATIVE_GL=1 opts out.  Non-Mesa drivers
     ignore the variable.  */
  if (FRAME_LRG_OUTPUT (f)->render_mode == 2
      && g_getenv ("MESA_LOADER_DRIVER_OVERRIDE") == NULL
      && g_getenv ("CMACS_LRG_VR_NATIVE_GL") == NULL)
    g_setenv ("MESA_LOADER_DRIVER_OVERRIDE", "zink", FALSE);
#endif

  lrg_zink_disable_reorder ();

  /* render_mode: 0 = 2d, 1 = 3d, 2 = 3dvr.  3d and 3dvr share the 3D surface
     (it owns the single raylib window); 3dvr then attaches an OpenXR service
     to it below, once the GL context exists.  */
  if (FRAME_LRG_OUTPUT (f)->render_mode != 0)
    {
      Lrg3DSurface *s3 = lrg_3d_surface_new (width, height, title);
      surface = LRG_FRAME_SURFACE (s3);

      /* Apply the launch SPEC tail (e.g. "per-window:workshop"): each
         ':'/','-separated token is an arrangement or environment id; the mode
         registry ignores any it does not recognise.  */
      if (lrg_requested_3d_spec != NULL && *lrg_requested_3d_spec != '\0')
        {
          char *spec = xstrdup (lrg_requested_3d_spec);
          char *save = NULL;
          char *tok = strtok_r (spec, ":,", &save);

          while (tok != NULL)
            {
              if (!lrg_3d_surface_set_arrangement_id (s3, tok))
                lrg_3d_surface_set_environment_id (s3, tok);
              tok = strtok_r (NULL, ":,", &save);
            }
          xfree (spec);
        }
    }
  else
    surface = LRG_FRAME_SURFACE (lrg_2d_surface_new (width, height, title));
  FRAME_LRG_OUTPUT (f)->surface = surface;

  /* Disable raylib's default "Escape quits" -- Emacs owns the ESC key.
     The OS window close button still sets grl_window_should_close, which
     the lrg read_socket maps to a delete-frame event.  */
  grl_input_set_exit_key (GRL_KEY_NULL);

  /* Make the OS window user-resizable -- raylib opens fixed-size windows by
     default (no corner-drag, no maximize button).  GRL_FLAG_WINDOW_RESIZABLE
     maps to GLFW_RESIZABLE; the resulting resize events are picked up in
     lrg_read_socket (grl_window_is_resized) and re-fit the Emacs frame via
     change_frame_size.  */
  win = lrg_frame_surface_get_window (surface);
  if (win == NULL)
    {
      /* The raylib window / GL context could not be created (e.g. no usable
         display -- graylib's grl_window_new now returns NULL instead of a
         half-built window).  Drop the windowless surface so the frame is not
         left with one that later rendering would crash on, and report failure
         to the caller (Flrg_create_frame).  */
      FRAME_LRG_OUTPUT (f)->surface = NULL;
      g_object_unref (surface);
      return NULL;
    }
  grl_window_set_state (win, GRL_FLAG_WINDOW_RESIZABLE);

  lrg_window_services_up (win);

#ifdef HAVE_CMACS_LRGVR
  /* --lrg=3dvr: the 3D surface and its GL context exist now, which is what
     OpenXR binds to.  Without a headset runtime, stay a desktop 3D frame
     rather than refusing to start.  */
  if (FRAME_LRG_OUTPUT (f)->render_mode == 2)
    {
      char *err = NULL;

      if (!cmacs_lrgvr_attach (f, &err))
        {
          fprintf (stderr, "emacs: --lrg=3dvr: no VR (%s); showing 3D on the "
                   "desktop instead\n", err != NULL ? err : "unknown error");
          xfree (err);
        }
    }
#endif

  return win;
}

/* Return the GrlWindow backing F, or NULL.  */
GrlWindow *
lrg_window_of_frame (struct frame *f)
{
  LrgFrameSurface *s;

  if (!FRAME_LRG_P (f))
    return NULL;
  s = FRAME_LRG_SURFACE (f);
  if (s == NULL)
    return NULL;
  return lrg_frame_surface_get_window (s);
}

/* Begin a render frame on F's surface.  */
void
lrg_window_begin (struct frame *f)
{
  LrgFrameSurface *s = FRAME_LRG_SURFACE (f);
  if (s != NULL)
    lrg_frame_surface_begin_frame (s);
}

/* Present F's surface (swap buffers).  */
void
lrg_window_end (struct frame *f)
{
  LrgFrameSurface *s = FRAME_LRG_SURFACE (f);
  if (s != NULL)
    lrg_frame_surface_end_frame (s);
}

/* Tear down F's surface and its window.  */
void
lrg_window_destroy (struct frame *f)
{
  LrgFrameSurface *s = FRAME_LRG_SURFACE (f);
  if (s != NULL)
    {
#ifdef HAVE_CMACS_LRGVR
      cmacs_lrgvr_detach ();
#endif
      /* On the window's connection: gone before the window is.  */
      lrg_window_services_down ();
      g_clear_object (&s);
      FRAME_LRG_OUTPUT (f)->surface = NULL;
    }
}

/* DPI scale factor of F (1.0 if no surface yet).  */
double
lrg_frame_scale_factor (struct frame *f)
{
  LrgFrameSurface *s;

  if (!FRAME_LRG_P (f))
    return 1.0;
  s = FRAME_LRG_SURFACE (f);
  if (s == NULL)
    return 1.0;
  return (double) lrg_frame_surface_get_scale (s);
}

/* ============================================================ scale ==

   A frame pixel is a framebuffer pixel.  On a scaled Wayland output GLFW
   makes a framebuffer larger than the window (GLFW_SCALE_FRAMEBUFFER, which
   raylib only turns off in a build without X11), while the pointer, window
   sizes and the input method's rectangle stay in window units.  On X11, and
   on an unscaled output, the two are the same.  */

static double lrg_scale_x = 1.0, lrg_scale_y = 1.0;

/* Framebuffer pixels per window unit along one axis; 1 when unknown (a
   minimized window has no size).  */
static double
lrg_axis_scale (int framebuffer, int window)
{
  if (framebuffer <= 0 || window <= 0)
    return 1.0;
  return (double) framebuffer / (double) window;
}

/* Have raylib report the pointer in frame pixels.  After every poll: raylib
   puts the mouse scale back to 1 whenever the framebuffer changes size.  */
void
lrg_window_sync_scale (void)
{
  GLFWwindow *win = lrg_served_window ? glfwGetCurrentContext () : NULL;
  int ww = 0, wh = 0, fw = 0, fh = 0;

  if (win == NULL)
    return;
  glfwGetWindowSize (win, &ww, &wh);
  glfwGetFramebufferSize (win, &fw, &fh);
  lrg_scale_x = lrg_axis_scale (fw, ww);
  lrg_scale_y = lrg_axis_scale (fh, wh);
  grl_input_set_mouse_scale ((gfloat) lrg_scale_x, (gfloat) lrg_scale_y);
}

/* Turn a size in frame pixels into window units, which is what resizing the
   window takes.  */
void
lrg_window_unscale (int *width, int *height)
{
  *width = max (1, (int) (*width / lrg_scale_x + 0.5));
  *height = max (1, (int) (*height / lrg_scale_y + 0.5));
}

DEFUN ("cmacs-lrgterm--window-scale", Fcmacs_lrgterm__window_scale,
       Scmacs_lrgterm__window_scale, 0, 2, 0,
       doc: /* Return the framebuffer pixels per window unit, as (X . Y).
With FRAMEBUFFER and WINDOW, two sizes along one axis, return the scale
computed from them instead.  */)
  (Lisp_Object framebuffer, Lisp_Object window)
{
  if (NILP (framebuffer))
    return Fcons (make_float (lrg_scale_x), make_float (lrg_scale_y));
  CHECK_FIXNUM (framebuffer);
  CHECK_FIXNUM (window);
  return make_float (lrg_axis_scale ((int) XFIXNUM (framebuffer),
                                     (int) XFIXNUM (window)));
}

/* ======================================================= GL context ==

   raylib draws into whatever GL context is current.  WebKit, in this process
   for gsurf's pages, makes one of its own current in its callbacks and leaves
   it there; drawing then crashed in the GL driver.  GLFW does not notice (it
   only remembers what it set), so EGL is asked.  */

void
lrg_window_make_current (void)
{
  static void *(*current_context) (void);
  GLFWwindow *win = lrg_served_window ? glfwGetCurrentContext () : NULL;

  if (win == NULL || glfwGetPlatform () != LRG_GLFW_PLATFORM_WAYLAND)
    return;
  if (current_context == NULL)
    current_context
      = (void *(*) (void)) glfwGetProcAddress ("eglGetCurrentContext");
  if (current_context != NULL
      && current_context () != glfwGetEGLContext (win))
    glfwMakeContextCurrent (win);
}

/* =================================================== pointer shapes == */

#define LRG_CURSOR(shape) ((Emacs_Cursor) (intptr_t) ((shape) + 1))

/* The shape on screen; -1 before the first.  raylib makes a new GLFW cursor
   at every call, so only a change is told.  */
static int lrg_shown_pointer = -1;

/* Fill in F's shapes, for xdisp.c to choose from.  raylib knows no
   hourglass; the arrow stands in.  */
void
lrg_init_frame_cursors (struct frame *f)
{
  struct lrg_output *o = FRAME_LRG_OUTPUT (f);

  o->text_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_IBEAM);
  o->nontext_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_ARROW);
  o->modeline_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_ARROW);
  o->hourglass_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_ARROW);
  o->hand_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_POINTING_HAND);
  o->horizontal_drag_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_EW);
  o->vertical_drag_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_NS);
  o->left_edge_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_EW);
  o->right_edge_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_EW);
  o->top_edge_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_NS);
  o->bottom_edge_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_NS);
  o->top_left_corner_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_NWSE);
  o->bottom_right_corner_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_NWSE);
  o->top_right_corner_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_NESW);
  o->bottom_left_corner_cursor = LRG_CURSOR (GRL_MOUSE_CURSOR_RESIZE_NESW);
  o->current_cursor = o->nontext_cursor;
}

void
lrg_show_pointer (Emacs_Cursor cursor)
{
  int shape = (int) (intptr_t) cursor - 1;

  if (shape < GRL_MOUSE_CURSOR_DEFAULT || shape > GRL_MOUSE_CURSOR_NOT_ALLOWED
      || shape == lrg_shown_pointer || lrg_served_window == NULL)
    return;
  lrg_shown_pointer = shape;
  grl_input_set_mouse_cursor ((GrlMouseCursor) shape);
}

/* Over an embedded view, or outside of every 3D panel.  */
void
lrg_show_default_pointer (void)
{
  lrg_show_pointer (LRG_CURSOR (GRL_MOUSE_CURSOR_ARROW));
}

DEFUN ("cmacs-lrgterm--pointer-shape", Fcmacs_lrgterm__pointer_shape,
       Scmacs_lrgterm__pointer_shape, 0, 0, 0,
       doc: /* Return the pointer shape last shown, a GrlMouseCursor number.
2 is the text beam, 4 the hand; -1 before the first.  For tests.  */)
  (void)
{
  return make_fixnum (lrg_shown_pointer);
}

/* =========================================== characters of a chord ==

   GLFW reports a key by its place on a US keyboard, and gives no character
   while Ctrl or Alt is held -- except to its "char mods" callback, which
   gets every character with the layout and Shift applied.  Those of chords
   are kept here for lrg_drain_keys, which pairs them with their keys.  */

#define LRG_CHORD_MAX 32
static int lrg_chord_chars[LRG_CHORD_MAX];
static int lrg_n_chord_chars;

void
lrg_push_chord_char (int c)
{
  if (lrg_n_chord_chars < LRG_CHORD_MAX)
    lrg_chord_chars[lrg_n_chord_chars++] = c;
}

static void
lrg_char_mods_cb (GLFWwindow *win, unsigned int c, int mods)
{
  (void) win;
  if ((mods & (GRL_EVENT_MOD_CONTROL | GRL_EVENT_MOD_ALT)) != 0
      && c <= MAX_UNICODE_CHAR)
    lrg_push_chord_char ((int) c);
}

/* The character that KEY (a GrlKey: its US character) stands for in a
   chord.  NAME is what the layout has on that key without Shift, or NULL;
   CHARS are the *N_CHARS characters that came with chords and have found no
   key yet, from which the one used is taken away.  */
static int
lrg_chord_char (int key, bool shift, const char *name,
                int *chars, int *n_chars)
{
  static const char us_plain[] = "`1234567890-=[]\\;',./";
  static const char us_shift[] = "~!@#$%^&*()_+{}|:\"<>?";
  int base = 0, c = 0, i, used = -1;

  /* One character: a key named "Space" would be no name of a character.  */
  if (name != NULL && g_utf8_validate (name, -1, NULL)
      && g_utf8_strlen (name, -1) == 1)
    base = (int) g_unichar_tolower (g_utf8_get_char (name));

  /* The key's own character, in either case; else the oldest, which is what
     Shift or another level made of this key.  */
  for (i = 0; base != 0 && i < *n_chars && used < 0; i++)
    if ((int) g_unichar_tolower ((gunichar) chars[i]) == base)
      used = i;
  if (used < 0 && *n_chars > 0)
    used = 0;
  if (used >= 0)
    {
      c = chars[used];
      *n_chars -= used + 1;
      memmove (chars, chars + used + 1, *n_chars * sizeof *chars);
      return c;
    }

  /* None came (X11 makes control characters of them, which GLFW drops): the
     layout's plain character, or the US one of a key it has no name for.  */
  c = base != 0 ? base : (int) g_unichar_tolower ((gunichar) key);
  if (shift && c < 128)
    {
      const char *at = c != 0 ? strchr (us_plain, c) : NULL;

      if (at != NULL && c == (int) g_unichar_tolower ((gunichar) key))
        c = (unsigned char) us_shift[at - us_plain];
    }
  return c;
}

/* NAMED is false while no key ever came: GLFW reads the keymap for a key's
   name, and crashes without one (a seat that has no keyboard).  */
int
lrg_take_chord_char (int key, bool shift, bool named)
{
  const char *name = NULL;

  if (named && lrg_served_window != NULL)
    name = GetKeyName (key);
  return lrg_chord_char (key, shift, name, lrg_chord_chars,
                         &lrg_n_chord_chars);
}

/* No key is waiting for them: the repeats of a held chord.  */
void
lrg_forget_chord_chars (void)
{
  lrg_n_chord_chars = 0;
}

DEFUN ("cmacs-lrgterm--chord-char", Fcmacs_lrgterm__chord_char,
       Scmacs_lrgterm__chord_char, 4, 4, 0,
       doc: /* Return (CHAR . REST), the character KEY types in a chord.
KEY is the key's US character, SHIFT whether Shift is held, NAME the
layout's character on it (a string) or nil, and CHARS the characters that
came with chords.  REST is CHARS without what was used.  For tests.  */)
  (Lisp_Object key, Lisp_Object shift, Lisp_Object name, Lisp_Object chars)
{
  int buf[LRG_CHORD_MAX];
  int n = 0, c;
  Lisp_Object rest = Qnil;

  CHECK_CHARACTER (key);
  if (!NILP (name))
    CHECK_STRING (name);
  for (; CONSP (chars) && n < LRG_CHORD_MAX; chars = XCDR (chars))
    {
      CHECK_CHARACTER (XCAR (chars));
      buf[n++] = (int) XFIXNAT (XCAR (chars));
    }
  c = lrg_chord_char ((int) XFIXNAT (key), !NILP (shift),
                      NILP (name) ? NULL : SSDATA (name), buf, &n);
  while (n > 0)
    rest = Fcons (make_fixnum (buf[--n]), rest);
  return Fcons (make_fixnum (c), rest);
}

/* ==================================================== input methods ==

   LrgInputMethod is told where the caret is and whether text is written,
   and hands us, its client, the text from inside of lrg_window_input_tick:
   finished text becomes key events like typed characters, the preedit a
   PREEDIT_TEXT_EVENT as in pgtkim.c.  Lisp (cmacs-lrg-input.el) decides
   when text is written; keys that are commands never reach an input
   method.  */

static LrgInputMethod *lrg_im;
static LrgCanvas *lrg_im_canvas;        /* empty: the update asks for one */
static bool lrg_im_shown;               /* Lisp was given a preedit */
static bool lrg_im_wanted;              /* Lisp: a buffer that takes text */
static bool lrg_im_on;                  /* what was told last */
static bool lrg_im_reset;               /* give up what is being composed */
static float lrg_im_caret[4];           /* in window units */

/* The tick under way, for the client and the signal handler.  */
static struct
{
  struct frame *f;
  struct input_event *hold_quit;
  int count;
} lrg_im_tick;

/* Longer commits go as one event: the keyboard buffer has room for 4096.  */
#define LRG_IM_MAX_KEYS 512

static void
lrg_im_store_arg (Lisp_Object arg)
{
  struct input_event ie;

  EVENT_INIT (ie);
  ie.kind = PREEDIT_TEXT_EVENT;
  ie.arg = arg;
  ie.timestamp = cmacs_lrgterm_now_ms ();
  lrg_im_tick.count += cmacs_lrgterm_store_event (lrg_im_tick.f,
                                                  lrg_im_tick.hold_quit, &ie);
}

/* TEXT as a list of the form pgtk-preedit-text takes, underlined.  */
static void
lrg_im_preedit (LrgInputMethod *im, const gchar *text, gint cursor,
                gpointer data)
{
  (void) im;
  (void) cursor;
  (void) data;
  if (lrg_im_tick.f == NULL || (text == NULL && !lrg_im_shown))
    return;
  lrg_im_shown = text != NULL;
  lrg_im_store_arg (text == NULL ? Qnil
                    : list1 (list2 (build_string_from_utf8 (text),
                                    Fcons (intern_c_string ("ul"), Qt))));
}

static void
lrg_im_commit (LrgInputMethod *im, const gchar *text, gpointer data)
{
  const gchar *p;

  (void) im;
  (void) data;
  if (lrg_im_tick.f == NULL)
    return;
  if (g_utf8_strlen (text, -1) > LRG_IM_MAX_KEYS)
    {
      lrg_im_store_arg (list2 (intern_c_string ("commit"),
                               build_string_from_utf8 (text)));
      return;
    }
  for (p = text; *p != '\0'; p = g_utf8_next_char (p))
    {
      gunichar c = g_utf8_get_char (p);
      struct input_event ie;

      /* A control character would be a command (RET, C-x).  */
      if (c < 0x20 || (c >= 0x7f && c < 0xa0))
        continue;
      EVENT_INIT (ie);
      ie.kind = (c < 128 ? ASCII_KEYSTROKE_EVENT
                 : MULTIBYTE_CHAR_KEYSTROKE_EVENT);
      ie.code = c;
      ie.timestamp = cmacs_lrgterm_now_ms ();
      lrg_im_tick.count
        += cmacs_lrgterm_store_event (lrg_im_tick.f, lrg_im_tick.hold_quit,
                                      &ie);
    }
}

static void
lrg_im_delete (LrgInputMethod *im, guint before, guint after, gpointer data)
{
  /* Switched off just now: keys are commands, and so would this be.  */
  if (lrg_im_tick.f == NULL || !lrg_im_on)
    return;
  lrg_im_preedit (im, NULL, 0, data);
  lrg_im_store_arg (list3 (intern_c_string ("delete"),
                           make_uint (before), make_uint (after)));
}

/* What the input method did in one step.  Text that was still under way
   when it was switched off comes too, and is dropped: in a buffer whose
   keys are commands it would run them.  */
static void
lrg_im_client (LrgInputMethod *im, const gchar *commit, const gchar *preedit,
               gint cursor, gpointer data)
{
  if (!lrg_im_on)
    commit = preedit = NULL;
  /* One that goes on being composed is only replaced: no flicker.  */
  if (preedit == NULL || commit != NULL)
    lrg_im_preedit (im, NULL, 0, data);
  if (commit != NULL)
    lrg_im_commit (im, commit, data);
  if (preedit != NULL)
    lrg_im_preedit (im, preedit, cursor, data);
}

/* The window pixel that shows frame pixel (FX, FY) of F.  The same in 2D.
   In 3D the panels only tell the way back, so look for it: the best of a
   grid over the window, then of finer ones around that.  */
static void
lrg_window_pixel_of_frame (struct frame *f, int fx, int fy, int *mx, int *my)
{
  GrlWindow *win = lrg_window_of_frame (f);
  int w, h, level, best_x, best_y;
  double cx, cy, half_w, half_h, best = -1;

  *mx = best_x = fx;
  *my = best_y = fy;
  if (win == NULL || !LRG_IS_3D_SURFACE (FRAME_LRG_SURFACE (f)))
    return;
  w = grl_window_get_width (win);
  h = grl_window_get_height (win);
  cx = w / 2.0;
  cy = h / 2.0;
  half_w = cx;
  half_h = cy;
  for (level = 0; level < 5; level++)
    {
      int i, j, n = level == 0 ? 16 : 6;

      for (j = 0; j <= n; j++)
        for (i = 0; i <= n; i++)
          {
            int x = (int) (cx + half_w * (2.0 * i / n - 1));
            int y = (int) (cy + half_h * (2.0 * j / n - 1));
            int px, py;
            double d;

            if (x < 0 || y < 0 || x >= w || y >= h
                || !lrg_pick_frame_xy (f, x, y, &px, &py))
              continue;
            d = ((double) (px - fx) * (px - fx)
                 + (double) (py - fy) * (py - fy));
            if (best < 0 || d < best)
              {
                best = d;
                best_x = x;
                best_y = y;
              }
          }
      cx = best_x;
      cy = best_y;
      half_w = half_w * 2 / n;
      half_h = half_h * 2 / n;
    }
  if (best < 0)
    return;
  *mx = best_x;
  *my = best_y;
}

/* The selected window's cursor in window units, into lrg_im_caret.  False
   when the selected window is not on F or a child frame of it.  */
static bool
lrg_im_find_caret (struct frame *f)
{
  static int last[5];
  static int age;
  struct frame *sf = SELECTED_FRAME ();
  struct window *w;
  int at[5], mx, my, bx, by;

  if (!FRAME_LIVE_P (sf) || !FRAME_LRG_P (sf)
      || (sf != f && FRAME_PARENT_FRAME (sf) != f))
    return false;
  w = XWINDOW (sf->selected_window);
  if (!WINDOW_LEAF_P (w))
    return false;
  at[0] = WINDOW_TEXT_TO_FRAME_PIXEL_X (w, max (0, w->phys_cursor.x));
  at[1] = WINDOW_TO_FRAME_PIXEL_Y (w, max (0, w->phys_cursor.y));
  at[2] = FRAME_COLUMN_WIDTH (sf);
  at[3] = w->phys_cursor_height > 0 ? w->phys_cursor_height
          : FRAME_LINE_HEIGHT (sf);
  if (sf != f)
    {
      at[0] += sf->left_pos;
      at[1] += sf->top_pos;
    }
  at[4] = LRG_IS_3D_SURFACE (FRAME_LRG_SURFACE (f));
  /* In 3D the camera moves under a caret that stays: look twice a second.  */
  if (memcmp (at, last, sizeof at) == 0 && (at[4] == 0 || ++age < 30))
    return true;
  memcpy (last, at, sizeof at);
  age = 0;
  lrg_window_pixel_of_frame (f, at[0], at[1], &mx, &my);
  lrg_window_pixel_of_frame (f, at[0] + at[2], at[1] + at[3], &bx, &by);
  lrg_im_caret[0] = (float) (mx / lrg_scale_x);
  lrg_im_caret[1] = (float) (my / lrg_scale_y);
  lrg_im_caret[2] = (float) (max (1, bx - mx) / lrg_scale_x);
  lrg_im_caret[3] = (float) (max (1, by - my) / lrg_scale_y);
  return true;
}

/* Whether the keys typed now are text.  In the middle of a key sequence
   (C-x) they are not, nor where a command asks for one key in the echo
   area.  While a command runs the last answer stands: Emacs looks for input
   during redisplay too, and switching off there would end the composing
   whose first characters are just being inserted.  */
static bool
lrg_im_text_expected (void)
{
  if (!lrg_im_wanted || cursor_in_echo_area)
    return false;
  if (!NILP (Vthis_command))
    return lrg_im_on;
  return this_command_key_count == 0;
}

/* Drop what is being composed: the caret was moved from under it.  */
void
lrg_input_method_reset (void)
{
  if (lrg_im != NULL && lrg_input_method_get_composing (lrg_im))
    lrg_im_reset = true;
}

DEFUN ("cmacs-lrg--set-input-method", Fcmacs_lrg__set_input_method,
       Scmacs_lrg__set_input_method, 1, 1, 0,
       doc: /* Let the desktop's input method write in the lrg frame if ON.
The caller says whether the keys typed now are text; `cmacs-lrg-input-method'
is the user's option.  Returns ON.  */)
  (Lisp_Object on)
{
  lrg_im_wanted = !NILP (on);
  return on;
}

DEFUN ("cmacs-lrgterm-input-method-state",
       Fcmacs_lrgterm_input_method_state, Scmacs_lrgterm_input_method_state,
       0, 0, 0,
       doc: /* Return what the lrg frame's input method is doing, a plist.
:available -- whether the compositor offers input methods (Wayland's
              text-input-v3; on X11 the window library asks XIM itself)
:wanted    -- whether Lisp wants one here, see `cmacs-lrg-input-method'
:enabled   -- whether it was told that text is written now
:composing -- whether something is being composed
:caret     -- the caret it was told, (X Y WIDTH HEIGHT) in window units  */)
  (void)
{
  return listn (10,
                intern_c_string (":available"),
                (lrg_im != NULL && lrg_input_method_get_available (lrg_im)
                 ? Qt : Qnil),
                intern_c_string (":wanted"), lrg_im_wanted ? Qt : Qnil,
                intern_c_string (":enabled"), lrg_im_on ? Qt : Qnil,
                intern_c_string (":composing"),
                (lrg_im != NULL && lrg_input_method_get_composing (lrg_im)
                 ? Qt : Qnil),
                intern_c_string (":caret"),
                list4 (make_float (lrg_im_caret[0]),
                       make_float (lrg_im_caret[1]),
                       make_float (lrg_im_caret[2]),
                       make_float (lrg_im_caret[3])));
}

/* TESTING: what to do at the next tick, as lrg_im_client would.  */
static Lisp_Object lrg_im_injected;

DEFUN ("cmacs-lrgterm--inject-input-method",
       Fcmacs_lrgterm__inject_input_method,
       Scmacs_lrgterm__inject_input_method, 1, 3, 0,
       doc: /* TESTING: have the input method do one thing at the next poll.
ACTION is `preedit' with A a string or nil, `commit' with A a string, or
`delete' with A and B the bytes before and after the caret.  It is dropped,
as the real one's would be, unless the input method is enabled then.  */)
  (Lisp_Object action, Lisp_Object a, Lisp_Object b)
{
  CHECK_SYMBOL (action);
  lrg_im_injected = nconc2 (lrg_im_injected, list1 (list3 (action, a, b)));
  return Qt;
}

static void
lrg_im_send_injected (void)
{
  Lisp_Object todo = lrg_im_injected;

  lrg_im_injected = Qnil;
  for (; CONSP (todo); todo = XCDR (todo))
    {
      Lisp_Object action = XCAR (XCAR (todo));
      Lisp_Object a = XCAR (XCDR (XCAR (todo)));
      Lisp_Object b = XCAR (XCDR (XCDR (XCAR (todo))));

      if (!lrg_im_on)
        continue;
      if (EQ (action, intern_c_string ("preedit")))
        lrg_im_preedit (lrg_im, STRINGP (a) ? SSDATA (a) : NULL, 0, NULL);
      else if (EQ (action, intern_c_string ("commit")) && STRINGP (a))
        lrg_im_commit (lrg_im, SSDATA (a), NULL);
      else if (EQ (action, intern_c_string ("delete")) && FIXNATP (a)
               && FIXNATP (b))
        lrg_im_delete (lrg_im, (guint) XFIXNAT (a), (guint) XFIXNAT (b),
                       NULL);
    }
}

/* ======================================================== clipboard ==

   GLFW reads the clipboard by waiting for its owner, however long that
   takes: forever, when the owner is a GTK window of this very process, or
   hangs.  On Wayland it is therefore never asked.  LrgClipboardReader gets
   the owner's data with a limit on time and size, and what we put there
   ourselves is answered from our own copy.  */

#define LRG_GLFW_TEXT_TYPE "text/plain;charset=utf-8"

static LrgClipboardReader *lrg_clip;
static Lisp_Object lrg_clip_own;        /* the text we put there, or nil */
static gint64 lrg_clip_own_time;
static guint lrg_clip_serial;           /* the last change looked at */
static enum
{
  LRG_CLIP_FOREIGN,                     /* another program's, or unknown */
  LRG_CLIP_OFFERED,                     /* ours, not yet confirmed */
  LRG_CLIP_OWNED
} lrg_clip_state;
static bool lrg_clip_other_since;       /* foreign news while OFFERED */

/* How long the compositor may take to confirm what we offered.  */
#define LRG_CLIP_CONFIRM_US (500 * 1000)

static bool
lrg_on_wayland (void)
{
  return (lrg_served_window != NULL
          && glfwGetPlatform () == LRG_GLFW_PLATFORM_WAYLAND);
}

/* Whether the clipboard offers just what GLFW offers, so that it may be
   GLFW in this process that owns it.  */
static bool
lrg_clip_like_ours (void)
{
  g_auto (GStrv) types = lrg_clipboard_reader_get_types (lrg_clip);

  return (types[0] != NULL && types[1] == NULL
          && strcmp (types[0], LRG_GLFW_TEXT_TYPE) == 0);
}

/* Take note of what is on the clipboard.  The first news after our offer is
   that offer coming back.  Later news of the same kind may still be ours --
   it is repeated when the window gets the focus -- but may be another raylib
   program's, so then the clipboard is read, which is right either way.  */
static void
lrg_clip_update (void)
{
  guint serial;

  if (lrg_clip == NULL)
    return;
  lrg_clipboard_reader_update (lrg_clip);
  serial = lrg_clipboard_reader_get_serial (lrg_clip);
  if (lrg_clip_state == LRG_CLIP_OFFERED)
    {
      bool late = (g_get_monotonic_time () - lrg_clip_own_time
                   > LRG_CLIP_CONFIRM_US);

      if (serial != lrg_clip_serial)
        {
          if (!late && lrg_clip_like_ours ())
            lrg_clip_state = LRG_CLIP_OWNED;
          else
            lrg_clip_other_since = true;
        }
      if (late && lrg_clip_other_since)
        lrg_clip_state = LRG_CLIP_FOREIGN;
    }
  else if (serial != lrg_clip_serial)
    lrg_clip_state = LRG_CLIP_FOREIGN;
  lrg_clip_serial = serial;
}

static bool
lrg_clip_is_ours (void)
{
  lrg_clip_update ();
  return STRINGP (lrg_clip_own) && lrg_clip_state != LRG_CLIP_FOREIGN;
}

static void
lrg_clip_read_cb (GObject *source, GAsyncResult *result, gpointer data)
{
  (void) source;
  *(GAsyncResult **) data = g_object_ref (result);
}

static gboolean
lrg_clip_wake (gpointer data)
{
  (void) data;
  return G_SOURCE_CONTINUE;
}

/* The clipboard's content of type MIME, at most MAX_BYTES of it, or NULL.
   Waits for the owner, TIMEOUT seconds at most; C-g ends it.

   The owner may be this process.  GTK and GLFW each have their own Wayland
   connection and serve a request only when their events are looked at, so
   both are, meanwhile.  GLFW's only when it can be the owner: a mouse press
   arriving in between would miss raylib's edge detection.  */
static GBytes *
lrg_clip_read (const char *mime, double timeout, gsize max_bytes,
               GError **error)
{
  GMainContext *context = g_main_context_new ();
  g_autoptr (GCancellable) cancellable = g_cancellable_new ();
  GSource *wake = g_timeout_source_new (4);
  GAsyncResult *result = NULL;
  gint64 end = g_get_monotonic_time () + (gint64) (timeout * G_USEC_PER_SEC);
  bool glfw = lrg_clip_like_ours ();
  bool timed_out = false;
  GBytes *bytes;
  int i;

  block_input ();
  g_main_context_push_thread_default (context);
  g_source_set_callback (wake, lrg_clip_wake, NULL, NULL);
  g_source_attach (wake, context);
  lrg_clipboard_reader_read_async (lrg_clip, mime, max_bytes, cancellable,
                                   lrg_clip_read_cb, &result);
  while (result == NULL)
    {
      g_main_context_iteration (context, TRUE);
      if (result != NULL)
        break;
      if (!NILP (Vquit_flag) && NILP (Vinhibit_quit))
        break;
      if (g_get_monotonic_time () > end)
        {
          timed_out = true;
          break;
        }
      if (glfw)
        glfwPollEvents ();
      for (i = 0; i < 16 && g_main_context_pending (NULL); i++)
        g_main_context_iteration (NULL, FALSE);
    }
  if (result == NULL)
    {
      /* A cancelled read of a pipe ends at once.  */
      g_cancellable_cancel (cancellable);
      while (result == NULL)
        g_main_context_iteration (context, TRUE);
    }
  bytes = lrg_clipboard_reader_read_finish (lrg_clip, result, error);
  if (bytes == NULL && timed_out)
    {
      g_clear_error (error);
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT,
                   "its owner did not answer in %g seconds", timeout);
    }
  g_object_unref (result);
  g_source_destroy (wake);
  g_source_unref (wake);
  g_main_context_pop_thread_default (context);
  g_main_context_unref (context);
  unblock_input ();
  return bytes;
}

/* lrg_clip_read into a unibyte string; nil, and a message, on failure.  */
static Lisp_Object
lrg_clip_read_string (const char *mime, Lisp_Object timeout,
                      Lisp_Object max_bytes)
{
  g_autoptr (GError) err = NULL;
  double seconds = NUMBERP (timeout) ? XFLOATINT (timeout) : 1.0;
  gsize max = (FIXNATP (max_bytes) ? (gsize) XFIXNAT (max_bytes)
               : (gsize) 64 * 1024 * 1024);
  GBytes *bytes = lrg_clip_read (mime, max (0.0, min (seconds, 60.0)), max,
                                 &err);
  Lisp_Object string = Qnil;
  gsize size;
  const char *data;

  if (bytes == NULL)
    {
      Lisp_Object why = build_string (err != NULL ? err->message : "no data");

      g_clear_error (&err);
      maybe_quit ();
      message3_nolog (concat2 (build_string ("Clipboard: "), why));
      return Qnil;
    }
  data = g_bytes_get_data (bytes, &size);
  string = make_unibyte_string (size > 0 ? data : "", (ptrdiff_t) size);
  g_bytes_unref (bytes);
  return string;
}

DEFUN ("lrg-set-clipboard", Flrg_set_clipboard, Slrg_set_clipboard, 1, 1, 0,
       doc: /* Put TEXT (a string) on the lrg window's system clipboard.
Returns TEXT.  Used by the lrg gui-backend-set-selection method for CLIPBOARD.  */)
  (Lisp_Object text)
{
  Lisp_Object enc;

  CHECK_STRING (text);
  if (lrg_served_window == NULL)
    return text;
  enc = ENCODE_UTF_8 (text);
  block_input ();
  lrg_clip_update ();
  grl_window_set_clipboard_text (lrg_served_window, SSDATA (enc));
  unblock_input ();
  lrg_clip_own = Fsubstring_no_properties (text, Qnil, Qnil);
  lrg_clip_own_time = g_get_monotonic_time ();
  lrg_clip_state = LRG_CLIP_OFFERED;
  lrg_clip_other_since = false;
  return text;
}

DEFUN ("lrg-get-clipboard", Flrg_get_clipboard, Slrg_get_clipboard, 0, 2, 0,
       doc: /* Return the lrg window's system clipboard text as a string, or nil.
What this window put there is answered from its own copy.  Another
program is given TIMEOUT seconds (default 1) and MAX-BYTES bytes (default
64 MiB); past either, say so in the echo area and return nil.
Used by the lrg gui-backend-get-selection method for CLIPBOARD.  */)
  (Lisp_Object timeout, Lisp_Object max_bytes)
{
  static const char *const text_types[] =
    { LRG_GLFW_TEXT_TYPE, "UTF8_STRING", "text/plain;charset=UTF-8",
      "text/plain", "TEXT", "STRING" };
  Lisp_Object data;
  gchar *text;
  int i;

  if (lrg_served_window == NULL)
    return Qnil;
  if (lrg_on_wayland () && lrg_clip != NULL)
    {
      if (lrg_clip_is_ours ())
        return Fcopy_sequence (lrg_clip_own);
      for (i = 0; i < countof (text_types); i++)
        if (lrg_clipboard_reader_has_type (lrg_clip, text_types[i]))
          {
            data = lrg_clip_read_string (text_types[i], timeout, max_bytes);
            return (NILP (data) ? Qnil
                    : code_convert_string_norecord (data, Qutf_8, false));
          }
      return Qnil;
    }

  /* X11: GLFW answers from its own copy when the window owns the clipboard,
     and otherwise asks the owner through the X server.  */
  block_input ();
  text = grl_window_get_clipboard_text (lrg_served_window);
  unblock_input ();
  if (text == NULL)
    return Qnil;
  data = build_string_from_utf8 (text);
  g_free (text);
  return data;
}

DEFUN ("lrg-clipboard-types", Flrg_clipboard_types, Slrg_clipboard_types,
       0, 0, 0,
       doc: /* Return the types the clipboard offers, a list of strings.
MIME types, and whatever else its owner calls them.  nil when it is empty,
and on X11, where only text can be had (see `lrg-get-clipboard').  */)
  (void)
{
  g_auto (GStrv) types = NULL;
  Lisp_Object list = Qnil;
  int i;

  if (!lrg_on_wayland () || lrg_clip == NULL)
    return Qnil;
  if (lrg_clip_is_ours ())
    return list1 (build_string (LRG_GLFW_TEXT_TYPE));
  types = lrg_clipboard_reader_get_types (lrg_clip);
  for (i = (int) g_strv_length (types) - 1; i >= 0; i--)
    list = Fcons (make_unibyte_string (types[i], strlen (types[i])), list);
  return list;
}

DEFUN ("lrg-get-clipboard-data", Flrg_get_clipboard_data,
       Slrg_get_clipboard_data, 1, 3, 0,
       doc: /* Return the clipboard's content of TYPE, a unibyte string.
TYPE is a string of `lrg-clipboard-types', such as "image/png"; return nil
when the clipboard has none.  TIMEOUT and MAX-BYTES are as for
`lrg-get-clipboard'.  The bytes are another program's: treat them like a
file from a stranger.  */)
  (Lisp_Object type, Lisp_Object timeout, Lisp_Object max_bytes)
{
  CHECK_STRING (type);
  if (!lrg_on_wayland () || lrg_clip == NULL)
    return Qnil;
  if (lrg_clip_is_ours ())
    return (strcmp (SSDATA (type), LRG_GLFW_TEXT_TYPE) == 0
            ? ENCODE_UTF_8 (lrg_clip_own) : Qnil);
  if (!lrg_clipboard_reader_has_type (lrg_clip, SSDATA (type)))
    return Qnil;
  return lrg_clip_read_string (SSDATA (type), timeout, max_bytes);
}

DEFUN ("lrg-clipboard-owned-p", Flrg_clipboard_owned_p,
       Slrg_clipboard_owned_p, 0, 0, 0,
       doc: /* Return t if what the lrg window copied is on the clipboard.
nil also means that it is not certain: on X11, and after the window got the
focus back.  */)
  (void)
{
  return (lrg_on_wayland () && lrg_clip != NULL && lrg_clip_is_ours ()
          ? Qt : Qnil);
}

/* ==================================================== window's life == */

static void
lrg_window_services_up (GrlWindow *win)
{
  lrg_served_window = win;
  lrg_shown_pointer = -1;
  glfwSetCharModsCallback (glfwGetCurrentContext (), lrg_char_mods_cb);
  /* Num Lock in the modifiers of each event, for the keypad.  */
  glfwSetInputMode (glfwGetCurrentContext (), LRG_GLFW_LOCK_KEY_MODS, 1);
  if (!lrg_on_wayland ())
    return;
  lrg_im = lrg_input_method_new ();
  lrg_im_canvas = lrg_canvas_new ();
  lrg_im_shown = false;
  lrg_input_method_set_enabled (lrg_im, false);
  lrg_input_method_set_client (lrg_im, lrg_im_client, NULL, NULL);
  g_signal_connect (lrg_im, "delete-surrounding", G_CALLBACK (lrg_im_delete),
                    NULL);
  lrg_clip = lrg_clipboard_reader_new ();
  lrg_clip_serial = 0;
  lrg_clip_state = LRG_CLIP_FOREIGN;
}

static void
lrg_window_services_down (void)
{
  lrg_served_window = NULL;
  g_clear_object (&lrg_im);
  g_clear_object (&lrg_im_canvas);
  g_clear_object (&lrg_clip);
  lrg_im_on = false;
  lrg_clip_own = Qnil;
  lrg_clip_state = LRG_CLIP_FOREIGN;
  lrg_n_chord_chars = 0;
  lrg_scale_x = lrg_scale_y = 1.0;
}

/* Once after every poll of F's window: the input method and the clipboard.
   ALLOWED is false while the keys are not Emacs's own (a page or a menu has
   them).  Returns the number of events stored.  */
int
lrg_window_input_tick (struct frame *f, struct input_event *hold_quit,
                       bool allowed)
{
  bool on;

  block_input ();
  lrg_clip_update ();
  on = (allowed && !lrg_im_reset && lrg_im_text_expected ()
        && lrg_im_find_caret (f));
  lrg_im_reset = false;
  lrg_im_tick.f = f;
  lrg_im_tick.hold_quit = hold_quit;
  lrg_im_tick.count = 0;
  lrg_im_on = on;
  if (lrg_im != NULL)
    {
      lrg_input_method_set_enabled (lrg_im, on);
      lrg_input_method_set_client_rect (lrg_im, lrg_im_caret[0],
                                        lrg_im_caret[1], lrg_im_caret[3]);
      lrg_input_method_update (lrg_im, lrg_im_canvas, 1.0f);
    }
  if (!NILP (lrg_im_injected))
    lrg_im_send_injected ();
  lrg_im_tick.f = NULL;
  unblock_input ();
  return lrg_im_tick.count;
}

void
syms_of_cmacs_lrgwindow (void)
{
  staticpro (&lrg_im_injected);
  lrg_im_injected = Qnil;
  staticpro (&lrg_clip_own);
  lrg_clip_own = Qnil;
  defsubr (&Scmacs_lrgterm__window_scale);
  defsubr (&Scmacs_lrgterm__pointer_shape);
  defsubr (&Scmacs_lrgterm__chord_char);
  defsubr (&Scmacs_lrg__set_input_method);
  defsubr (&Scmacs_lrgterm_input_method_state);
  defsubr (&Scmacs_lrgterm__inject_input_method);
  defsubr (&Slrg_set_clipboard);
  defsubr (&Slrg_get_clipboard);
  defsubr (&Slrg_clipboard_types);
  defsubr (&Slrg_get_clipboard_data);
  defsubr (&Slrg_clipboard_owned_p);
}

#endif /* HAVE_CMACS_LRGTERM */
