/* cmacs-lrgscript-game-defuns.c --- elisp game loop registry + DEFUNs.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * The lisp side of the game-authoring layer: a per-game registry of loop-hook
 * closures keyed by an opaque game id, the dispatch entry the C game template
 * (cmacs-lrgscript-game.c) calls each frame, and the `cmacs-lrgscript-run-game'
 * / `cmacs-lrgscript-stop-game' commands.  Hooks are invoked through the
 * cmacs-eval-dispatch waiting_for_input guard so a signalled hook cannot abort
 * the compositor/main-thread frame loop.
 *
 * Includes lisp.h (never <libregnum.h>); talks to the libregnum side through
 * the opaque cmacs-libregnum.h view API and the glib-only game bridge. */

#include <config.h>

#ifdef HAVE_CMACS_LRGSCRIPT

#include "lisp.h"
#include "buffer.h"
#include "coding.h"   /* ENCODE_UTF_8 */
#include "cmacs-lrgscript.h"
#include "cmacs-lrgscript-game.h"
#include "cmacs-libregnum.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-gobject.h"
#include <glib.h>

/* game-id (fixnum) -> hook plist (:startup :update :fixed-update :draw
 * :shutdown :focus-gained :focus-lost -> function).  GC-rooted via staticpro. */
static Lisp_Object Vcmacs_lrgscript__games;

/* Cached hook keyword symbols. */
static Lisp_Object QCg_startup, QCg_update, QCg_fixed_update, QCg_draw,
  QCg_shutdown, QCg_focus_gained, QCg_focus_lost, QCg_level_ready, QCg_fit;

static guint64 cmacs_lrgscript__next_game_id = 1;

static void
ensure_games_table (void)
{
  if (NILP (Vcmacs_lrgscript__games))
    Vcmacs_lrgscript__games = CALLN (Fmake_hash_table, QCtest, Qeql);
}

static Lisp_Object
hook_keyword (CmacsLrgScriptHook hook)
{
  switch (hook)
    {
    case CMACS_LRGSCRIPT_HOOK_STARTUP:      return QCg_startup;
    case CMACS_LRGSCRIPT_HOOK_UPDATE:       return QCg_update;
    case CMACS_LRGSCRIPT_HOOK_FIXED_UPDATE: return QCg_fixed_update;
    case CMACS_LRGSCRIPT_HOOK_DRAW:         return QCg_draw;
    case CMACS_LRGSCRIPT_HOOK_SHUTDOWN:     return QCg_shutdown;
    case CMACS_LRGSCRIPT_HOOK_FOCUS_GAINED: return QCg_focus_gained;
    case CMACS_LRGSCRIPT_HOOK_FOCUS_LOST:   return QCg_focus_lost;
    default:                                return Qnil;
    }
}

/* Call FN, a hook of game GAME_ID, with NARGS (0 or 1) arguments.  Nothing
   gets out of it: see cmacs_dispatch_safe_callN_value.  */
static void
call_hook (guint64 game_id, Lisp_Object fn, int nargs, Lisp_Object arg)
{
  specpdl_ref count = SPECPDL_INDEX ();

  specbind (Qcmacs_lrgscript_game, make_uint (game_id));
  cmacs_dispatch_safe_callN_value (fn, nargs, nargs > 0 ? &arg : NULL);
  unbind_to (count, Qnil);
}

/* Called by the C game template each frame (from the FBO drive loop, a GLib
 * callback).  Dispatch the elisp hook under the input guard; a signalled hook
 * is caught (safe_callN_value returns nil) so the loop keeps running. */
gboolean
cmacs_lrgscript_game_dispatch (guint64 game_id, CmacsLrgScriptHook hook,
                               gdouble delta)
{
  Lisp_Object plist, key, fn;

  if (NILP (Vcmacs_lrgscript__games))
    return FALSE;

  plist = Fgethash (make_uint (game_id), Vcmacs_lrgscript__games, Qnil);
  if (NILP (plist))
    return FALSE;

  key = hook_keyword (hook);
  if (NILP (key))
    return FALSE;

  fn = Fplist_get (plist, key, Qnil);
  if (NILP (fn))
    return FALSE;

  if (hook == CMACS_LRGSCRIPT_HOOK_UPDATE
      || hook == CMACS_LRGSCRIPT_HOOK_FIXED_UPDATE)
    call_hook (game_id, fn, 1, make_float (delta));
  else
    call_hook (game_id, fn, 0, Qnil);

  return TRUE;
}

/* The level a game asked for is in, or is not.  Called from its frame.  */
void
cmacs_lrgscript_game_level_ready (guint64 game_id, const gchar *error)
{
  Lisp_Object plist, fn;

  if (NILP (Vcmacs_lrgscript__games))
    return;
  plist = Fgethash (make_uint (game_id), Vcmacs_lrgscript__games, Qnil);
  fn = Fplist_get (plist, QCg_level_ready, Qnil);
  if (!NILP (fn))
    call_hook (game_id, fn, 1, error != NULL ? build_string (error) : Qnil);
}

void
cmacs_lrgscript_game_forget (guint64 game_id)
{
  if (!NILP (Vcmacs_lrgscript__games))
    Fremhash (make_uint (game_id), Vcmacs_lrgscript__games);
}

DEFUN ("cmacs-lrgscript-run-game", Fcmacs_lrgscript_run_game,
       Scmacs_lrgscript_run_game, 2, 5, 0,
       doc: /* Run an Emacs-Lisp-authored libregnum game in BUFFER.
HOOKS is a plist of loop callbacks:

  :startup       (lambda ())        once, after the engine is up
  :update        (lambda (delta))   every frame (variable timestep)
  :fixed-update  (lambda (delta))   0-N times per frame (fixed timestep)
  :draw          (lambda ())        immediate-mode draw, after the scene
  :shutdown      (lambda ())        once, on teardown
  :focus-gained  (lambda ())        window/buffer gained focus
  :focus-lost    (lambda ())        window/buffer lost focus
  :level-ready   (lambda (error))   the level asked for with
                                    `cmacs-lrgscript-game-load-level' is in,
                                    or ERROR, a string, says why not

and, when `:fit' is non-nil, what `:draw' draws in WIDTH x HEIGHT is scaled to
the size of the view, which follows its window; otherwise `:draw' has the view
itself.  During a hook `cmacs-lrgscript-game' is the game's id.

TITLE is the game/window title; WIDTH and HEIGHT default to 640x480.  Returns
an integer game id.  The game renders into BUFFER's libregnum view and is
driven by the shared animation timer.  Signals `cmacs-lrgscript-error' on
failure.

Each hook is called through the signal-safe dispatch guard, so a signalled
hook is caught and the loop continues; wrap your hooks to log if you want to
see such errors.

usage: (cmacs-lrgscript-run-game BUFFER HOOKS &optional TITLE WIDTH HEIGHT)  */)
  (Lisp_Object buffer, Lisp_Object hooks, Lisp_Object title,
   Lisp_Object width, Lisp_Object height)
{
  CHECK_BUFFER (buffer);
  int w = NILP (width)  ? 640 : (CHECK_FIXNAT (width),  XFIXNUM (width));
  int h = NILP (height) ? 480 : (CHECK_FIXNAT (height), XFIXNUM (height));
  guint64 id = cmacs_lrgscript__next_game_id++;
  CmacsLibregnumView *v;
  void *ctx;
  char *err = NULL;
  Lisp_Object keep_title = Qnil;
  const char *ctitle = NULL;

  ensure_games_table ();
  Fputhash (make_uint (id), hooks, Vcmacs_lrgscript__games);

  v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v)
    v = cmacs_libregnum_view_new (buffer, w, h);
  if (!v)
    {
      Fremhash (make_uint (id), Vcmacs_lrgscript__games);
      xsignal1 (Qcmacs_lrgscript_error, build_string ("could not create view"));
    }

  ctx = cmacs_libregnum_view_get_render_ctx (v);
  if (STRINGP (title))
    {
      keep_title = ENCODE_UTF_8 (title);
      ctitle = SSDATA (keep_title);
    }

  if (!cmacs_lrgscript_game_run_in_ctx (ctx, id, ctitle, w, h,
                                        !NILP (Fplist_get (hooks, QCg_fit,
                                                           Qnil)),
                                        &err))
    {
      Fremhash (make_uint (id), Vcmacs_lrgscript__games);
      Lisp_Object m = build_string (err ? err : "game startup failed");
      g_free (err);
      xsignal1 (Qcmacs_lrgscript_error, m);
    }

  /* The :startup hook has run by now, and may have done anything. */
  v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v)
    return make_uint (id);

  /* Drive the game at 60 FPS; the timer idles when the buffer is off-screen. */
  cmacs_libregnum_view_set_animated (v, true, 60);
  cmacs_libregnum_view_request_redraw (v);
  return make_uint (id);
}

DEFUN ("cmacs-lrgscript-stop-game", Fcmacs_lrgscript_stop_game,
       Scmacs_lrgscript_stop_game, 1, 1, 0,
       doc: /* Stop the elisp game running in BUFFER and destroy its view.  */)
  (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsLibregnumView *v = cmacs_libregnum_view_for_buffer (buffer);
  if (v)
    cmacs_libregnum_view_destroy (v);
  return Qt;
}

static guint64
check_game (Lisp_Object id)
{
  CHECK_FIXNAT (id);
  return (guint64) XFIXNAT (id);
}

DEFUN ("cmacs-lrgscript-game-view", Fcmacs_lrgscript_game_view,
       Scmacs_lrgscript_game_view, 1, 1, 0,
       doc: /* Return (WIDTH HEIGHT SCALE X Y) for the game with ID.
WIDTH and HEIGHT are the size of its view in pixels.  A point (PX PY) of its
`:draw' hook is at (PX*SCALE+X PY*SCALE+Y) in the view.
Return nil when there is no such game any more.  */)
  (Lisp_Object id)
{
  gint w = 0, h = 0;
  gdouble scale, ox, oy;

  if (!cmacs_lrgscript_game_get_view (check_game (id), &w, &h, &scale,
                                      &ox, &oy))
    return Qnil;
  return list5 (make_fixnum (w), make_fixnum (h), make_float (scale),
                make_float (ox), make_float (oy));
}

DEFUN ("cmacs-lrgscript-game-load-level", Fcmacs_lrgscript_game_load_level,
       Scmacs_lrgscript_game_load_level, 2, 4, 0,
       doc: /* Load the libregnum level FILE into the game with ID.
FILE becomes a world that is stepped and drawn under what the game's `:draw'
hook draws.  It is loaded before the game's next frame, and the game's
`:level-ready' hook is then called.  Loading blocks Emacs for as long as FILE
names things that are not in libregnum's asset cache yet;
`cmacs-lrgscript-play' has them made by another process first.

QUALITY is the name of an `LrgRenderQuality' level ("low"), or nil for what
FILE says.  The scripts of the level, which can be native code, are left out
unless SCRIPTS is non-nil.  A game takes one level.  */)
  (Lisp_Object id, Lisp_Object file, Lisp_Object quality, Lisp_Object scripts)
{
  guint64 game = check_game (id);
  Lisp_Object path;

  CHECK_STRING (file);
  if (!NILP (quality))
    CHECK_STRING (quality);
  path = ENCODE_FILE (Fexpand_file_name (file, Qnil));
  if (!cmacs_lrgscript_game_set_level (game, SSDATA (path),
                                       NILP (quality) ? NULL
                                       : SSDATA (quality),
                                       !NILP (scripts)))
    xsignal1 (Qcmacs_lrgscript_error,
              build_string ("no such game or render quality, or the game"
                            " has a level already"));
  return Qt;
}

DEFUN ("cmacs-lrgscript-game-world", Fcmacs_lrgscript_game_world,
       Scmacs_lrgscript_game_world, 1, 1, 0,
       doc: /* Return the LrgWorld3D of the game with ID, a GObject.
nil without a level, or before it is loaded.  Use it with `gi-method'.  */)
  (Lisp_Object id)
{
  gpointer world = cmacs_lrgscript_game_get_world (check_game (id));
  return world != NULL ? cmacs_gobject_wrap (G_OBJECT (world)) : Qnil;
}

DEFUN ("cmacs-lrgscript-game-renderer", Fcmacs_lrgscript_game_renderer,
       Scmacs_lrgscript_game_renderer, 1, 1, 0,
       doc: /* Return the LrgWorld3DRenderer of the game with ID, a GObject.
nil without a level, or before it is loaded.  Use it with `gi-method'.  */)
  (Lisp_Object id)
{
  gpointer renderer = cmacs_lrgscript_game_get_renderer (check_game (id));
  return renderer != NULL ? cmacs_gobject_wrap (G_OBJECT (renderer)) : Qnil;
}

DEFUN ("cmacs-lrgscript--bake-level", Fcmacs_lrgscript__bake_level,
       Scmacs_lrgscript__bake_level, 1, 1, 0,
       doc: /* Make what the level FILE names, into libregnum's asset cache.
This can take minutes and blocks, so it refuses to run in an Emacs that
somebody uses: only with --batch.  Prints lines of "PERCENT NAME".  */)
  (Lisp_Object file)
{
  Lisp_Object path;
  gchar *err = NULL;

  CHECK_STRING (file);
  if (!noninteractive)
    error ("Only for a batch Emacs");
  path = ENCODE_FILE (Fexpand_file_name (file, Qnil));
  if (!cmacs_lrgscript_bake_level (SSDATA (path), &err))
    {
      Lisp_Object msg = build_string (err);
      g_free (err);
      xsignal1 (Qcmacs_lrgscript_error, msg);
    }
  return Qt;
}

void
syms_of_cmacs_lrgscript_game_defuns (void)
{
  QCg_startup      = intern_c_string (":startup");
  QCg_update       = intern_c_string (":update");
  QCg_fixed_update = intern_c_string (":fixed-update");
  QCg_draw         = intern_c_string (":draw");
  QCg_shutdown     = intern_c_string (":shutdown");
  QCg_focus_gained = intern_c_string (":focus-gained");
  QCg_focus_lost   = intern_c_string (":focus-lost");
  QCg_level_ready  = intern_c_string (":level-ready");
  QCg_fit          = intern_c_string (":fit");
  staticpro (&QCg_level_ready);
  staticpro (&QCg_fit);
  staticpro (&QCg_startup);
  staticpro (&QCg_update);
  staticpro (&QCg_fixed_update);
  staticpro (&QCg_draw);
  staticpro (&QCg_shutdown);
  staticpro (&QCg_focus_gained);
  staticpro (&QCg_focus_lost);

  Vcmacs_lrgscript__games = Qnil;
  staticpro (&Vcmacs_lrgscript__games);

  defsubr (&Scmacs_lrgscript_run_game);
  defsubr (&Scmacs_lrgscript_stop_game);
  defsubr (&Scmacs_lrgscript_game_view);
  defsubr (&Scmacs_lrgscript_game_load_level);
  defsubr (&Scmacs_lrgscript_game_world);
  defsubr (&Scmacs_lrgscript_game_renderer);
  defsubr (&Scmacs_lrgscript__bake_level);

  DEFSYM (Qcmacs_lrgscript_game, "cmacs-lrgscript-game");
  DEFVAR_LISP ("cmacs-lrgscript-game", Vcmacs_lrgscript_game,
               doc: /* The id of the game whose hook is running, else nil.  */);
  Vcmacs_lrgscript_game = Qnil;
}

#endif /* HAVE_CMACS_LRGSCRIPT */
