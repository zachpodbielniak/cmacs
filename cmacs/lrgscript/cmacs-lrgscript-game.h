/* cmacs-lrgscript-game.h --- elisp-authored libregnum games.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * The game-authoring layer: an LrgGameTemplate subclass (CmacsLrgScriptGame,
 * in cmacs-lrgscript-game.c) whose loop vfuncs dispatch to a set of Emacs Lisp
 * hooks, so a complete game can be written in `.el' and run in a
 * cmacs-libregnum buffer.  Hooks are keyed by an opaque game id and dispatched
 * lisp-side (cmacs-lrgscript-game-defuns.c) under the input guard with
 * per-frame error isolation.
 *
 * glib-only (no lisp.h, no <libregnum.h>) so it bridges the two halves. */

#ifndef CMACS_LRGSCRIPT_GAME_H
#define CMACS_LRGSCRIPT_GAME_H

#include <config.h>

#ifdef HAVE_CMACS_LRGSCRIPT

#include <glib.h>

G_BEGIN_DECLS

/* The loop hooks a game may provide.  STARTUP/SHUTDOWN/DRAW/FOCUS_* take no
 * delta; UPDATE/FIXED_UPDATE receive the frame delta (seconds). */
typedef enum
{
  CMACS_LRGSCRIPT_HOOK_STARTUP,
  CMACS_LRGSCRIPT_HOOK_UPDATE,
  CMACS_LRGSCRIPT_HOOK_FIXED_UPDATE,
  CMACS_LRGSCRIPT_HOOK_DRAW,
  CMACS_LRGSCRIPT_HOOK_SHUTDOWN,
  CMACS_LRGSCRIPT_HOOK_FOCUS_GAINED,
  CMACS_LRGSCRIPT_HOOK_FOCUS_LOST
} CmacsLrgScriptHook;

/* Dispatch a game hook to its elisp callback (lisp side,
 * cmacs-lrgscript-game-defuns.c).  Runs under the waiting_for_input guard and
 * catches signals so a buggy hook never aborts the frame loop.  Returns TRUE
 * if a hook was registered and ran. */
gboolean cmacs_lrgscript_game_dispatch (guint64            game_id,
                                        CmacsLrgScriptHook hook,
                                        gdouble            delta);

/* A game's level is in, or could not be loaded: ERROR says why, NULL when it
 * is.  Lisp side; calls the game's `:level-ready' hook.  */
void cmacs_lrgscript_game_level_ready (guint64 game_id, const gchar *error);

/* A game is gone for good; forget its hooks.  Lisp side.  */
void cmacs_lrgscript_game_forget (guint64 game_id);

/* Build a CmacsLrgScriptGame bound to GAME_ID and host it in the render ctx
 * RENDER_CTX (opaque; a CmacsLibregnumRenderCtx*).  With FIT, what the draw
 * hook draws in WIDTH x HEIGHT is scaled to the size of the view.  Implemented
 * libregnum-side in cmacs-lrgscript-game.c.  On failure returns FALSE and sets
 * *ERR (g_free). */
gboolean cmacs_lrgscript_game_run_in_ctx (gpointer     render_ctx,
                                          guint64      game_id,
                                          const gchar *title,
                                          gint         width,
                                          gint         height,
                                          gboolean     fit,
                                          gchar      **err);

/* The size of a game's view, and where a point of the draw hook lands in it:
 * at (X * *SCALE + *OX, Y * *SCALE + *OY).  FALSE when there is no such game. */
gboolean cmacs_lrgscript_game_get_view (guint64  game_id,
                                        gint    *width,
                                        gint    *height,
                                        gdouble *scale,
                                        gdouble *ox,
                                        gdouble *oy);

/* Load the level at PATH into a game before its next frame, when GL can be
 * used.  QUALITY is a level of LrgRenderQuality ("low"), or NULL for the
 * level's own.  Without SCRIPTS the level's scripts are taken out first.
 * cmacs_lrgscript_game_level_ready says how it went.  FALSE when there is no
 * such game or quality. */
gboolean cmacs_lrgscript_game_set_level (guint64      game_id,
                                         const gchar *path,
                                         const gchar *quality,
                                         gboolean     scripts);

/* The LrgWorld3D and LrgWorld3DRenderer of a game with a level, borrowed; NULL
 * before it is in. */
gpointer cmacs_lrgscript_game_get_world (guint64 game_id);
gpointer cmacs_lrgscript_game_get_renderer (guint64 game_id);

/* Make everything the level at PATH names that takes time -- meshes from
 * recipes, textures, skies, grooms -- and leave it in libregnum's asset cache.
 * Needs no GL.  Blocks; for a process of its own.  Prints progress to stdout,
 * a line of "PERCENT NAME" at a time.  On failure returns FALSE and sets *ERR
 * (g_free). */
gboolean cmacs_lrgscript_bake_level (const gchar *path, gchar **err);

G_END_DECLS

#endif /* HAVE_CMACS_LRGSCRIPT */
#endif /* CMACS_LRGSCRIPT_GAME_H */
