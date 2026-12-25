/* cmacs-lrgscript-game.c --- LrgGameTemplate subclass that dispatches to elisp.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * CmacsLrgScriptGame is an LrgGameTemplate whose loop vfuncs
 * (post_startup / post_update / fixed_update / post_draw / shutdown /
 * on_focus_*) call into a set of Emacs Lisp hooks bound to a game id.  This
 * is what lets a whole libregnum game be authored in `.el' and driven in a
 * cmacs-libregnum buffer through the existing FBO game host.
 *
 * Includes <libregnum.h> (the template base + the render ctx host entry) and
 * never lisp.h; the actual elisp dispatch is delegated to
 * cmacs_lrgscript_game_dispatch() (lisp side), which applies the
 * waiting_for_input guard and per-frame error isolation. */

#include <config.h>

#ifdef HAVE_CMACS_LRGSCRIPT

#include <libregnum.h>
#include <raylib.h>
#include <stdio.h>
#include <glib.h>
#include <gio/gio.h>

#include "cmacs-libregnum-render.h"   /* cmacs_libregnum_render_ctx_host_game */
#include "cmacs-lrgscript-game.h"

#define CMACS_TYPE_LRGSCRIPT_GAME (cmacs_lrgscript_game_get_type ())
G_DECLARE_FINAL_TYPE (CmacsLrgScriptGame, cmacs_lrgscript_game,
                      CMACS, LRGSCRIPT_GAME, LrgGameTemplate)

struct _CmacsLrgScriptGame
{
  LrgGameTemplate     parent_instance;
  guint64             game_id;

  /* The canvas the draw hook thinks it has, and how it is put in the view. */
  gint                canvas_w;
  gint                canvas_h;
  gboolean            fit;

  /* A 3D level under the drawing; all NULL without one. */
  gchar              *level_path;       /* to load before the next frame */
  gchar              *level_quality;
  gboolean            level_scripts;
  LrgWorld3D         *world;
  LrgWorld3DRenderer *renderer;
  LrgCamera3D        *camera;           /* for a level that has none */
  gdouble             frame_time;       /* seconds, of the last update */
};

G_DEFINE_FINAL_TYPE (CmacsLrgScriptGame, cmacs_lrgscript_game,
                     LRG_TYPE_GAME_TEMPLATE)

/* guint64 id -> CmacsLrgScriptGame, borrowed.  Lisp asks by id, and may ask
   for a game that is gone.  */
static GHashTable *games;

static CmacsLrgScriptGame *
find_game (guint64 id)
{
  return games != NULL ? g_hash_table_lookup (games, &id) : NULL;
}

/* ── The level ────────────────────────────────────────────────────── */

/* Whether a component description makes something that runs a script.  */
static gboolean
runs_scripts (LrgComponentDesc *desc, LrgRegistry *registry)
{
  const gchar *name = lrg_component_desc_get_type_name (desc);
  GType type = G_TYPE_INVALID;

  if (name == NULL)
    return FALSE;
  if (registry != NULL)
    type = lrg_registry_lookup (registry, name);
  if (type == G_TYPE_INVALID || type == G_TYPE_NONE)
    type = g_type_from_name (name);
  return (type != G_TYPE_INVALID && type != G_TYPE_NONE
          && g_type_is_a (type, LRG_TYPE_SCRIPT_COMPONENT));
}

/* Take every script off NODE and what is below it; returns how many.  This
   has to be before the level becomes a world: a script starts when its node
   does.  */
static guint
drop_scripts (LrgNode *node, LrgRegistry *registry)
{
  GPtrArray *parts;
  guint n = 0;

  parts = lrg_node_get_scripts (node);
  while (parts != NULL && parts->len > 0
         && lrg_node_remove_script_at (node, parts->len - 1))
    n++;

  parts = lrg_node_get_components (node);
  for (guint i = parts != NULL ? parts->len : 0; i > 0; i--)
    if (runs_scripts (g_ptr_array_index (parts, i - 1), registry)
        && lrg_node_remove_component_at (node, i - 1))
      n++;

  parts = lrg_node_get_children (node);
  for (guint i = 0; parts != NULL && i < parts->len; i++)
    n += drop_scripts (g_ptr_array_index (parts, i), registry);
  return n;
}

/* Load SELF's level, now that a frame is being made and GL is current.  What
   takes long is in the asset cache by now (cmacs_lrgscript_bake_level).  */
static void
load_level (CmacsLrgScriptGame *self)
{
  g_autofree gchar *path = g_steal_pointer (&self->level_path);
  g_autofree gchar *dir = g_path_get_dirname (path);
  g_autoptr (LrgLevelSerializer) serializer = lrg_level_serializer_new ();
  g_autoptr (LrgLevel) level = NULL;
  g_autoptr (LrgWorld3D) world = NULL;
  g_autoptr (GError) error = NULL;
  LrgEngine *engine = lrg_engine_get_default ();
  guint dropped = 0;

  level = lrg_level_serializer_load_from_file (serializer, path, &error);
  if (level != NULL)
    {
      if (!self->level_scripts)
        dropped = drop_scripts (lrg_level_get_root (level),
                                lrg_engine_get_registry (engine));
      world = lrg_world3d_new ();
      if (lrg_level_instantiate_3d_with_base_dir (level, world, engine, dir,
                                                  &error))
        {
          self->world = g_steal_pointer (&world);
          self->renderer = lrg_world3d_renderer_new ();
          lrg_world3d_renderer_set_base_dir (self->renderer, dir);
          if (self->level_quality != NULL)
            {
              g_autoptr (GEnumClass) levels
                = g_type_class_ref (LRG_TYPE_RENDER_QUALITY_LEVEL);
              GEnumValue *v
                = g_enum_get_value_by_nick (levels, self->level_quality);
              g_autoptr (LrgRenderQuality) quality
                = lrg_render_quality_new ((LrgRenderQualityLevel) v->value);

              lrg_world3d_renderer_set_quality (self->renderer, quality);
            }
        }
    }
  if (dropped > 0)
    g_message ("cmacs-lrgscript: %s: left out %u script%s", path, dropped,
               dropped == 1 ? "" : "s");
  cmacs_lrgscript_game_level_ready (self->game_id,
                                    self->world != NULL ? NULL
                                    : error != NULL ? error->message
                                    : "the level could not be loaded");
}

/* The level, over the whole view.  */
static void
draw_level (CmacsLrgScriptGame *self, gint width, gint height)
{
  LrgCamera3D *camera = NULL;

  /* EndDrawing never runs here, so raylib's frame time stands still.  */
  lrg_world3d_renderer_set_frame_time (self->renderer,
                                       (gfloat) (self->frame_time * 1000.0));

  if (lrg_world3d_get_active_camera (self->world) == NULL)
    {
      if (self->camera == NULL)
        {
          self->camera = lrg_camera3d_new ();
          lrg_camera3d_set_position_xyz (self->camera, 8.0f, 6.0f, 8.0f);
          lrg_camera3d_set_target_xyz (self->camera, 0.0f, 0.5f, 0.0f);
        }
      camera = self->camera;
    }
  lrg_world3d_renderer_render (self->renderer, self->world, camera, NULL,
                               width, height);
}

static void
drop_level (CmacsLrgScriptGame *self)
{
  if (self->renderer != NULL)
    lrg_world3d_renderer_release (self->renderer);
  g_clear_object (&self->renderer);
  g_clear_object (&self->camera);
  g_clear_object (&self->world);
  g_clear_pointer (&self->level_path, g_free);
  g_clear_pointer (&self->level_quality, g_free);
}

/* ── Loop vfuncs -> elisp hooks ───────────────────────────────────── */

static void
cslg_post_startup (LrgGameTemplate *t)
{
  cmacs_lrgscript_game_dispatch (CMACS_LRGSCRIPT_GAME (t)->game_id,
                                 CMACS_LRGSCRIPT_HOOK_STARTUP, 0.0);
}

static void
cslg_post_update (LrgGameTemplate *t, gdouble delta)
{
  CmacsLrgScriptGame *self = CMACS_LRGSCRIPT_GAME (t);

  self->frame_time = delta;
  if (self->level_path != NULL)
    load_level (self);
  cmacs_lrgscript_game_dispatch (self->game_id,
                                 CMACS_LRGSCRIPT_HOOK_UPDATE, delta);
  if (self->world != NULL)
    lrg_world3d_step (self->world, delta);
}

static void
cslg_fixed_update (LrgGameTemplate *t, gdouble fixed_delta)
{
  cmacs_lrgscript_game_dispatch (CMACS_LRGSCRIPT_GAME (t)->game_id,
                                 CMACS_LRGSCRIPT_HOOK_FIXED_UPDATE, fixed_delta);
}

static void
cslg_post_draw (LrgGameTemplate *t)
{
  CmacsLrgScriptGame *self = CMACS_LRGSCRIPT_GAME (t);
  gint w = 0, h = 0;
  gdouble scale = 1.0, ox = 0.0, oy = 0.0;
  Camera2D canvas = { 0 };

  cmacs_lrgscript_game_get_view (self->game_id, &w, &h, &scale, &ox, &oy);
  if (self->world != NULL && w > 0 && h > 0)
    draw_level (self, w, h);

  canvas.offset.x = (float) ox;
  canvas.offset.y = (float) oy;
  canvas.zoom = (float) scale;
  BeginMode2D (canvas);
  cmacs_lrgscript_game_dispatch (self->game_id,
                                 CMACS_LRGSCRIPT_HOOK_DRAW, 0.0);
  EndMode2D ();
}

static void
cslg_shutdown (LrgGameTemplate *t)
{
  cmacs_lrgscript_game_dispatch (CMACS_LRGSCRIPT_GAME (t)->game_id,
                                 CMACS_LRGSCRIPT_HOOK_SHUTDOWN, 0.0);
  drop_level (CMACS_LRGSCRIPT_GAME (t));
}

static void
cslg_finalize (GObject *object)
{
  CmacsLrgScriptGame *self = CMACS_LRGSCRIPT_GAME (object);

  drop_level (self);
  if (find_game (self->game_id) == self)
    g_hash_table_remove (games, &self->game_id);
  cmacs_lrgscript_game_forget (self->game_id);
  G_OBJECT_CLASS (cmacs_lrgscript_game_parent_class)->finalize (object);
}

static void
cslg_focus_gained (LrgGameTemplate *t)
{
  cmacs_lrgscript_game_dispatch (CMACS_LRGSCRIPT_GAME (t)->game_id,
                                 CMACS_LRGSCRIPT_HOOK_FOCUS_GAINED, 0.0);
}

static void
cslg_focus_lost (LrgGameTemplate *t)
{
  cmacs_lrgscript_game_dispatch (CMACS_LRGSCRIPT_GAME (t)->game_id,
                                 CMACS_LRGSCRIPT_HOOK_FOCUS_LOST, 0.0);
}

static void
cmacs_lrgscript_game_class_init (CmacsLrgScriptGameClass *klass)
{
  LrgGameTemplateClass *tc = LRG_GAME_TEMPLATE_CLASS (klass);

  G_OBJECT_CLASS (klass)->finalize = cslg_finalize;
  tc->post_startup    = cslg_post_startup;
  tc->post_update     = cslg_post_update;
  tc->fixed_update    = cslg_fixed_update;
  tc->post_draw       = cslg_post_draw;
  tc->shutdown        = cslg_shutdown;
  tc->on_focus_gained = cslg_focus_gained;
  tc->on_focus_lost   = cslg_focus_lost;
}

static void
cmacs_lrgscript_game_init (CmacsLrgScriptGame *self)
{
  self->game_id = 0;
}

/* ── Public: build + host ─────────────────────────────────────────── */

gboolean
cmacs_lrgscript_game_run_in_ctx (gpointer render_ctx, guint64 game_id,
                                 const gchar *title, gint width, gint height,
                                 gboolean fit, gchar **err)
{
  CmacsLrgScriptGame *g;

  if (render_ctx == NULL)
    {
      if (err) *err = g_strdup ("no render context for game");
      return FALSE;
    }

  g = g_object_new (CMACS_TYPE_LRGSCRIPT_GAME, NULL);
  g->game_id = game_id;
  g->canvas_w = width;
  g->canvas_h = height;
  g->fit = fit;
  if (games == NULL)
    games = g_hash_table_new_full (g_int64_hash, g_int64_equal, g_free, NULL);
  g_hash_table_insert (games, g_memdup2 (&game_id, sizeof game_id), g);
  if (title != NULL)
    lrg_game_template_set_title (LRG_GAME_TEMPLATE (g), title);
  if (width > 0 && height > 0)
    lrg_game_template_set_window_size (LRG_GAME_TEMPLATE (g), width, height);

  /* Transfers ownership of the game to the render ctx (or frees it on error). */
  return cmacs_libregnum_render_ctx_host_game (render_ctx,
                                               LRG_GAME_TEMPLATE (g), err);
}

gboolean
cmacs_lrgscript_game_get_view (guint64 game_id, gint *width, gint *height,
                               gdouble *scale, gdouble *ox, gdouble *oy)
{
  CmacsLrgScriptGame *g = find_game (game_id);

  if (g == NULL)
    return FALSE;
  /* The render ctx tells the template the size of its view, always.  */
  lrg_game_template_get_window_size (LRG_GAME_TEMPLATE (g), width, height);
  *scale = 1.0;
  *ox = *oy = 0.0;
  if (g->fit && g->canvas_w > 0 && g->canvas_h > 0
      && *width > 0 && *height > 0)
    {
      *scale = MIN ((gdouble) *width / g->canvas_w,
                    (gdouble) *height / g->canvas_h);
      *ox = (*width - g->canvas_w * *scale) / 2.0;
      *oy = (*height - g->canvas_h * *scale) / 2.0;
    }
  return TRUE;
}

gboolean
cmacs_lrgscript_game_set_level (guint64 game_id, const gchar *path,
                                const gchar *quality, gboolean scripts)
{
  CmacsLrgScriptGame *g = find_game (game_id);

  /* One level a game: replacing it from a hook would pull the world from
     under the frame that is being made.  */
  if (g == NULL || g->world != NULL || g->level_path != NULL)
    return FALSE;
  if (quality != NULL)
    {
      g_autoptr (GEnumClass) levels
        = g_type_class_ref (LRG_TYPE_RENDER_QUALITY_LEVEL);
      if (g_enum_get_value_by_nick (levels, quality) == NULL)
        return FALSE;
    }
  g_free (g->level_quality);
  g->level_path = g_strdup (path);
  g->level_quality = g_strdup (quality);
  g->level_scripts = scripts;
  return TRUE;
}

gpointer
cmacs_lrgscript_game_get_world (guint64 game_id)
{
  CmacsLrgScriptGame *g = find_game (game_id);
  return g != NULL ? g->world : NULL;
}

gpointer
cmacs_lrgscript_game_get_renderer (guint64 game_id)
{
  CmacsLrgScriptGame *g = find_game (game_id);
  return g != NULL ? g->renderer : NULL;
}

/* ── Baking, in a process of its own ──────────────────────────────── */

/* Giving up at the end is the point: by then the cache is full, and the
   world is not wanted here.  */
static gboolean
bake_progress (gfloat fraction, const gchar *what, gpointer user_data)
{
  (void) user_data;
  printf ("%d %s\n", (gint) (fraction * 100.0f), what != NULL ? what : "");
  fflush (stdout);
  return fraction < 1.0f;
}

gboolean
cmacs_lrgscript_bake_level (const gchar *path, gchar **err)
{
  g_autoptr (LrgWorld3D) world = lrg_world3d_new ();
  g_autoptr (LrgLevel) level = NULL;
  g_autoptr (GError) error = NULL;

  level = lrg_level_load_world3d_with_progress (path, world, bake_progress,
                                                NULL, &error);
  if (level != NULL
      || g_error_matches (error, G_IO_ERROR, G_IO_ERROR_CANCELLED))
    return TRUE;
  *err = g_strdup (error != NULL ? error->message : "could not be loaded");
  return FALSE;
}

#endif /* HAVE_CMACS_LRGSCRIPT */
