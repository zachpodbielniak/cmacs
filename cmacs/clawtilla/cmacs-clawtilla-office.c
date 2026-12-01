/* Clawtilla fleet client for CMacs -- the drawn office in a libregnum view.

Copyright (C) 2026 Zach Podbielniak

This file is part of CMacs.

CMacs is free software: you can redistribute it and/or modify it under
the terms of the GNU Affero General Public License as published by the
Free Software Foundation, either version 3 of the License, or (at your
option) any later version.

CMacs is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public License for
more details.

You should have received a copy of the GNU Affero General Public License
along with CMacs.  If not, see <https://www.gnu.org/licenses/>.

SPDX-License-Identifier: AGPL-3.0-or-later  */

#include <config.h>

#ifdef HAVE_CMACS_CLAWTILLA_OFFICE

/* Sees <clawtilla.h> and libregnum, never lisp.h.  */
#include <stdbool.h>
#include <clawtilla.h>
#include <glib.h>
#include <math.h>
#include <string.h>

#include "office-feed.h"
#include "office-scene.h"

#include "cmacs-clawtilla.h"
#include "cmacs-clawtilla-office.h"
#include "cmacs-glib-loop.h"

/* The same scene and feed clawtilla's lrg client draws its office with
   (clients/lrg/lrg-office-view.c), hosted the same way, with one
   difference: that client is drained inside its own frame, where a GL
   context is current.  Here the feed's replies arrive on the cmacs
   context, between frames, when another view's context may be current or
   none.  So a callback that would load a texture only keeps what it was
   given, and `frame' loads it.  */

#define KEY_HOLD_US  (180 * 1000)
#define CLICK_SLOP   4.0

struct CmacsClawtOffice
{
  ClawtOfficeScene *scene;
  ClawtOfficeFeed *feed;
  ClawtClient *client;
  gulong event_handler;

  /* Waiting for a frame, when the GL context is current.  */
  gchar *pack_dir;
  JsonObject *world;
  gboolean needs_prepare;
  gchar *status;

  CmacsClawtOfficeClicked clicked;
  gpointer token;

  gint64 last_us;
  gboolean moving;
  guint64 frames;

  gdouble x, y, press_x, press_y, click_x, click_y;
  gdouble drag_dx, drag_dy, wheel;
  gboolean down[3];
  gboolean left_pressed, click_pending, dragged, shift;
  GHashTable *keys;             /* key -> until when, monotonic us */
};

static gchar *office_adapter_dir;

void
cmacs_clawt_office_set_adapter_dir (const char *dir)
{
  g_free (office_adapter_dir);
  office_adapter_dir = (dir != NULL && *dir != '\0')
                       ? g_canonicalize_filename (dir, "/") : NULL;
}

GModule *
cmacs_clawt_office_module_open (const gchar *path, GModuleFlags flags)
{
  g_autofree gchar *real = NULL;
  g_autofree gchar *parent = NULL;

  if (office_adapter_dir == NULL || path == NULL)
    return NULL;

  /* The parent after `..' is resolved, so a name cannot climb out. */
  real = g_canonicalize_filename (path, "/");
  parent = g_path_get_dirname (real);

  if (!g_str_equal (parent, office_adapter_dir))
    return NULL;

  return (g_module_open) (real, flags);
}

/* -- What the feed says.  -- */

static void
on_world (const gchar *pack_dir, JsonObject *world, gpointer data)
{
  CmacsClawtOffice *self = data;

  g_free (self->pack_dir);
  g_clear_pointer (&self->world, json_object_unref);
  self->pack_dir = g_strdup (pack_dir);
  self->world = world != NULL ? json_object_ref (world) : NULL;
}

static void
on_layout (JsonObject *layout, gpointer data)
{
  CmacsClawtOffice *self = data;

  clawt_office_scene_set_layout (self->scene, layout);
  self->moving = TRUE;
}

static void
on_color (const gchar *id, const gchar *color, gpointer data)
{
  clawt_office_scene_set_color (((CmacsClawtOffice *) data)->scene, id, color);
}

static void
on_status (const gchar *text, gpointer data)
{
  CmacsClawtOffice *self = data;

  g_free (self->status);
  self->status = g_strdup (text);
  clawt_office_scene_set_status (self->scene, text);
}

static void
on_character (const gchar *agent, const gchar *dir, JsonObject *character,
              gpointer data)
{
  CmacsClawtOffice *self = data;

  clawt_office_scene_set_character (self->scene, agent, dir, character);
  self->needs_prepare = TRUE;
}

static void
on_usage (JsonObject *usage, gpointer data)
{
  clawt_office_scene_set_usage (((CmacsClawtOffice *) data)->scene, usage);
}

static void
on_look (const gchar *id, const gchar *name, const gchar *face,
         gboolean has_avatar, gpointer data)
{
  clawt_office_scene_set_look (((CmacsClawtOffice *) data)->scene, id, name,
                               face, has_avatar);
}

static void
on_portrait (const gchar *id, const guint8 *rgba, gint size, const gchar *etag,
             gpointer data)
{
  CmacsClawtOffice *self = data;

  clawt_office_scene_set_portrait (self->scene, id, rgba, size, etag);
  self->needs_prepare = TRUE;
}

static void
on_body (const gchar *id, const gchar *dir, JsonObject *body, gpointer data)
{
  CmacsClawtOffice *self = data;

  clawt_office_scene_set_body (self->scene, id, dir, body);
  self->needs_prepare = TRUE;
}

static const ClawtOfficeFeedFuncs office_feed_funcs = {
  on_world, on_layout, on_color, on_status, on_character, on_usage,
  on_look, on_portrait, on_body
};

static void
on_event (ClawtClient *client, ClawtEvent *event, gpointer data)
{
  CmacsClawtOffice *self = data;

  (void) client;

  if (event != NULL && self->feed != NULL)
    clawt_office_feed_event (self->feed, event);
}

CmacsClawtOffice *
cmacs_clawt_office_new (uint64_t handle, const char *world,
                        CmacsClawtOfficeClicked clicked, gpointer token,
                        char **error)
{
  ClawtClient *client = cmacs_clawt_borrow_client (handle);
  CmacsClawtOffice *self;

  if (client == NULL)
    {
      *error = g_strdup ("that connection is gone");
      return NULL;
    }

  self = g_new0 (CmacsClawtOffice, 1);
  self->scene = clawt_office_scene_new ();
  self->client = g_object_ref (client);
  self->clicked = clicked;
  self->token = token;
  self->keys = g_hash_table_new_full (g_direct_hash, g_direct_equal,
                                      NULL, g_free);
  self->moving = TRUE;
  self->event_handler = g_signal_connect (client, "event",
                                          G_CALLBACK (on_event), self);
  self->feed = clawt_office_feed_new (client, cmacs_glib_get_context (),
                                      (world != NULL && *world != '\0')
                                      ? world : NULL,
                                      &office_feed_funcs, self);
  return self;
}

/* -- The guest.  -- */

static void
office_free (gpointer data)
{
  CmacsClawtOffice *self = data;

  if (self == NULL)
    return;

  /* The feed first: a reply in flight must find nobody to tell.  */
  g_clear_pointer (&self->feed, clawt_office_feed_free);
  g_clear_signal_handler (&self->event_handler, self->client);
  g_clear_object (&self->client);
  g_clear_pointer (&self->scene, clawt_office_scene_free);
  g_clear_pointer (&self->world, json_object_unref);
  g_clear_pointer (&self->keys, g_hash_table_unref);
  g_free (self->pack_dir);
  g_free (self->status);
  g_free (self);
}

static void
office_input (CmacsClawtOffice *self, gfloat dt, int width, int height)
{
  ClawtOfficeInput input;
  gint64 now = g_get_monotonic_time ();
  gboolean eaten;
  guint i;

  memset (&input, 0, sizeof input);
  input.dt = dt;
  input.view_w = (gfloat) width;
  input.view_h = (gfloat) height;
  input.x = (gfloat) self->x;
  input.y = (gfloat) self->y;
  input.pointer_valid = TRUE;
  input.dx = (gfloat) self->drag_dx;
  input.dy = (gfloat) self->drag_dy;
  input.wheel = (gfloat) self->wheel;
  input.left_down = self->down[0];
  input.right_down = self->down[1];
  input.middle_down = self->down[2];
  input.left_pressed = self->left_pressed;
  input.shift = self->shift;
  self->drag_dx = self->drag_dy = self->wheel = 0;
  self->left_pressed = FALSE;

  /* Emacs sends presses and repeats and no releases, so a key is held
     until a repeat is overdue.  */
  for (i = 0; i < clawt_office_binding_count (); i++)
    {
      guint key = clawt_office_binding_key (i);
      gint64 *until = g_hash_table_lookup (self->keys, GUINT_TO_POINTER (key));
      gboolean held = until != NULL && *until > now;

      clawt_office_input_note_key (&input, key,
                                   held && *until - now > KEY_HOLD_US - 20000,
                                   held);
      if (held)
        self->moving = TRUE;
    }

  eaten = clawt_office_scene_input (self->scene, &input);

  if (self->click_pending && !eaten)
    {
      const gchar *under = NULL;

      /* The usage board takes its clicks first. */
      if (!clawt_office_scene_click (self->scene, (gfloat) self->click_x,
                                     (gfloat) self->click_y))
        under = clawt_office_scene_pointer (self->scene,
                                            (gfloat) self->click_x,
                                            (gfloat) self->click_y);
      if (under != NULL && self->clicked != NULL)
        {
          g_autofree gchar *id = g_strdup (under);

          self->clicked (self->token, id);
        }
    }

  self->click_pending = FALSE;
  clawt_office_scene_pointer (self->scene, (gfloat) self->x, (gfloat) self->y);
}

static void
office_frame (gpointer data, int width, int height)
{
  CmacsClawtOffice *self = data;
  gint64 now = g_get_monotonic_time ();
  gfloat dt = self->last_us > 0
              ? (gfloat) (now - self->last_us) / (gfloat) G_USEC_PER_SEC : 0;

  self->last_us = now;
  self->frames++;
  self->moving = FALSE;

  if (self->world != NULL)
    {
      g_autoptr (GError) error = NULL;
      g_autoptr (JsonObject) world = g_steal_pointer (&self->world);

      if (!clawt_office_scene_load_world (self->scene, self->pack_dir, world,
                                          &error))
        {
          g_autofree gchar *line
            = g_strdup_printf ("The world did not load: %s",
                               error != NULL ? error->message : "?");

          on_status (line, self);
        }
      else
        /* "Fetching the world..." is over; the scene says the rest. */
        on_status (NULL, self);

      self->needs_prepare = TRUE;
      self->moving = TRUE;
    }

  if (self->needs_prepare)
    {
      self->needs_prepare = FALSE;
      clawt_office_scene_prepare (self->scene);
    }

  /* A view that was hidden comes back to one long step, not a replay. */
  dt = MIN (dt, 0.1f);
  office_input (self, dt, width, height);

  /* `update' bakes the map into a texture when its size changed, so it is
     here and not in `draw'.  */
  if (clawt_office_scene_update (self->scene, dt))
    self->moving = TRUE;
}

static void
office_draw (gpointer data, int width, int height)
{
  clawt_office_scene_draw (((CmacsClawtOffice *) data)->scene, width, height);
}

static void
office_pointer (gpointer data, double x, double y, guint mods)
{
  CmacsClawtOffice *self = data;
  double dx = x - self->x, dy = y - self->y;

  self->shift = (mods & 1u) != 0;

  if (self->down[0] && !self->dragged
      && (fabs (x - self->press_x) > CLICK_SLOP
          || fabs (y - self->press_y) > CLICK_SLOP))
    self->dragged = TRUE;

  if (self->down[1] || self->down[2] || (self->down[0] && self->dragged))
    {
      self->drag_dx += dx;
      self->drag_dy += dy;
    }

  self->x = x;
  self->y = y;
}

static void
office_button (gpointer data, int button, gboolean press, double x, double y,
               guint mods)
{
  CmacsClawtOffice *self = data;

  if (button < 0 || button > 2)
    return;

  self->shift = (mods & 1u) != 0;
  self->x = x;
  self->y = y;
  self->down[button] = press;

  if (button != 0)
    return;

  if (press)
    {
      self->left_pressed = TRUE;
      self->dragged = FALSE;
      self->press_x = x;
      self->press_y = y;
    }
  else if (!self->dragged)
    {
      self->click_pending = TRUE;
      self->click_x = x;
      self->click_y = y;
    }
}

static void
office_wheel (gpointer data, double dx, double dy)
{
  (void) dx;
  ((CmacsClawtOffice *) data)->wheel += dy;
}

const CmacsLibregnumGuest cmacs_clawt_office_guest = {
  office_frame, office_draw, office_pointer, office_button, office_wheel,
  office_free
};

/* -- From Lisp.  -- */

bool
cmacs_clawt_office_key (CmacsClawtOffice *self, unsigned key, bool shift)
{
  gint64 *until;

  if (clawt_office_binding_action (key) == CLAWT_OFFICE_BIND_NONE)
    return false;

  until = g_hash_table_lookup (self->keys, GUINT_TO_POINTER (key));

  if (until == NULL)
    {
      until = g_new (gint64, 1);
      g_hash_table_insert (self->keys, GUINT_TO_POINTER (key), until);
    }

  *until = g_get_monotonic_time () + KEY_HOLD_US;
  self->shift = shift;
  self->moving = TRUE;
  return true;
}

bool
cmacs_clawt_office_dismiss (CmacsClawtOffice *self)
{
  return clawt_office_scene_dismiss (self->scene);
}

void
cmacs_clawt_office_set_mode (CmacsClawtOffice *self, bool three_d)
{
  clawt_office_scene_set_mode (self->scene,
                               three_d ? CLAWT_OFFICE_SCENE_3D
                                       : CLAWT_OFFICE_SCENE_2D);
  self->moving = TRUE;
}

bool
cmacs_clawt_office_mode_3d (CmacsClawtOffice *self)
{
  return clawt_office_scene_get_mode (self->scene) == CLAWT_OFFICE_SCENE_3D;
}

bool
cmacs_clawt_office_has_3d (CmacsClawtOffice *self)
{
  return clawt_office_scene_has_3d (self->scene);
}

bool
cmacs_clawt_office_set_zoom (CmacsClawtOffice *self, const char *nick)
{
  ClawtOfficeZoom zoom;

  if (!clawt_office_zoom_from_nick (nick, &zoom))
    return false;

  clawt_office_scene_set_zoom (self->scene, zoom);
  self->moving = TRUE;
  return true;
}

bool
cmacs_clawt_office_set_usage (CmacsClawtOffice *self, const char *nick)
{
  ClawtOfficeUsagePlacement placement;

  if (!clawt_office_usage_placement_from_nick (nick, &placement))
    return false;

  clawt_office_scene_set_usage_placement (self->scene, placement);
  self->moving = TRUE;
  return true;
}

void
cmacs_clawt_office_focus (CmacsClawtOffice *self, const char *id)
{
  clawt_office_scene_set_focus (self->scene, id);
  self->moving = TRUE;
}

unsigned
cmacs_clawt_office_people (CmacsClawtOffice *self)
{
  return clawt_office_scene_n_participants (self->scene);
}

const char *
cmacs_clawt_office_status (CmacsClawtOffice *self)
{
  return self->status;
}

bool
cmacs_clawt_office_moving (CmacsClawtOffice *self)
{
  return self->moving || self->world != NULL;
}

uint64_t
cmacs_clawt_office_frames (CmacsClawtOffice *self)
{
  return self->frames;
}

#endif /* HAVE_CMACS_CLAWTILLA_OFFICE */
