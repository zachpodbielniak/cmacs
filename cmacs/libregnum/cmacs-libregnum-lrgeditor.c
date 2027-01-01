/* cmacs-libregnum-lrgeditor.c --- libregnum's lrgeditor shell, hosted.
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * The libregnum half of the embedded editor (see the header for the
 * design).  This TU sees <libregnum.h> and never lisp.h or any other
 * Emacs header: libregnum's raylib `Color' and pgtk's `Color' cannot
 * share a translation unit.  Nothing here evaluates Lisp. */

#include <config.h>

#ifdef HAVE_CMACS_LIBREGNUM

/* The editor application lives behind LRG_BUILD_EDITOR_UI in
 * <libregnum.h>; cmacs builds libregnum with its default BUILD_EDITOR_UI=1,
 * so the objects are in liblibregnum.a and only the headers need asking
 * for. */
#ifndef LRG_BUILD_EDITOR
#define LRG_BUILD_EDITOR 1
#endif
#ifndef LRG_BUILD_EDITOR_UI
#define LRG_BUILD_EDITOR_UI 1
#endif

#include "cmacs-libregnum-lrgeditor.h"
#include "../glib/cmacs-glib-loop.h"

#include <libregnum.h>
#include <string.h>

/* Clamp for one frame's delta: a view that was hidden for a minute must
 * not hand the play session a 60-second step. */
#define CMACS_LRGEDITOR_MAX_DT (0.1)

struct CmacsLrgeditorHost
{
  LrgEditor      *editor;   /* owned */
  LrgEditorApp   *app;      /* owned */

  /* The input being gathered for the next frame. */
  LrgCanvasInput  pending;

  /* State that persists across frames: where the pointer is, which
   * buttons and modifiers are held. */
  gfloat          pointer_x;
  gfloat          pointer_y;
  guint           buttons_down;
  guint           prev_buttons;
  guint           modifiers;

  gint64          last_frame_us;
  gint64          last_input_us;

  gulong          changed_id;
  gulong          replaced_id;
  gulong          handled_id;
  gboolean        level_changed;

  CmacsLrgeditorWakeFunc wake;
  gpointer        wake_data;
  GSource        *wake_source;   /* owned while pending */
};

/* What the protocol's generate.* methods answer here.  libregnum would
 * hand the prompt to whatever the `asset-generator' preference names --
 * an HTTP service that charges, for all this side knows -- with nobody
 * asked.  In cmacs every paid job goes through the spend gate of
 * cmacs/ai/cmacs-ai-media.c; this is not a second way around it. */
#define CMACS_LRGEDITOR_NO_GENERATE \
  "Generating assets is off in the editor inside cmacs: the request could " \
  "reach a service that charges, and nobody would have been asked. Use " \
  "M-x cmacs-ai-media (tool media_submit), which asks first, and import " \
  "the file it makes."

/* Reset the pending input to an empty frame that still carries the
 * persistent state (pointer, held buttons, modifiers). */
static void
host_reset_pending (CmacsLrgeditorHost *self)
{
  lrg_canvas_input_init (&self->pending);
  self->pending.pointer_x = self->pointer_x;
  self->pending.pointer_y = self->pointer_y;
  self->pending.buttons_down = self->buttons_down;
  self->pending.modifiers = (LrgInputModifiers) self->modifiers;
}

static gboolean
host_wake_idle (gpointer user_data)
{
  CmacsLrgeditorHost *self = user_data;

  g_clear_pointer (&self->wake_source, g_source_unref);
  if (self->wake != NULL)
    self->wake (self->wake_data);
  return G_SOURCE_REMOVE;
}

/* Something changed from outside.  The picture is drawn from an idle
 * source: we may be inside a request handler or the editor's own frame,
 * and a wake draws at once. */
static void
host_wake (CmacsLrgeditorHost *self)
{
  self->last_input_us = g_get_monotonic_time ();
  if (self->wake == NULL || self->wake_source != NULL)
    return;
  self->wake_source = g_idle_source_new ();
  g_source_set_priority (self->wake_source, G_PRIORITY_DEFAULT);
  g_source_set_callback (self->wake_source, host_wake_idle, self, NULL);
  g_source_attach (self->wake_source, cmacs_glib_get_context ());
}

static void
host_on_level_changed (gpointer instance, gpointer user_data)
{
  CmacsLrgeditorHost *self = user_data;

  (void) instance;
  self->level_changed = TRUE;
  /* While a level plays it changes every frame, and is drawn anyway.  */
  if (!lrg_editor_app_is_playing (self->app))
    host_wake (self);
}

static void
host_on_handled (gpointer server, const gchar *method, gpointer user_data)
{
  (void) server;
  (void) method;
  host_wake (user_data);
}

static JsonNode *
host_refuse_generate (LrgEditorServer *server, JsonObject *params,
                      gpointer user_data, GError **error)
{
  (void) server;
  (void) params;
  (void) user_data;
  g_set_error_literal (error, LRG_EDITOR_SERVER_ERROR,
                       LRG_EDITOR_SERVER_ERROR_FAILED,
                       CMACS_LRGEDITOR_NO_GENERATE);
  return NULL;
}

/* generate.status, in the shape libregnum gives it, says why. */
static JsonNode *
host_generate_status (LrgEditorServer *server, JsonObject *params,
                      gpointer user_data, GError **error)
{
  JsonObject *o = json_object_new ();
  JsonNode *node = json_node_new (JSON_NODE_OBJECT);

  (void) server;
  (void) params;
  (void) user_data;
  (void) error;
  json_object_set_boolean_member (o, "enabled", FALSE);
  json_object_set_string_member (o, "reason", CMACS_LRGEDITOR_NO_GENERATE);
  json_object_set_array_member (o, "kinds", json_array_new ());
  json_node_take_object (node, o);
  return node;
}

/* "level-replaced" carries the new LrgLevel before the user data. */
static void
host_on_level_replaced (gpointer instance, gpointer level, gpointer user_data)
{
  (void) level;
  host_on_level_changed (instance, user_data);
}

static void
host_touch (CmacsLrgeditorHost *self)
{
  self->last_input_us = g_get_monotonic_time ();
}

CmacsLrgeditorHost *
cmacs_lrgeditor_host_new (const char *settings_path, gboolean ray_tracing,
                          char **error_msg)
{
  LrgEditorServer *server;
  CmacsLrgeditorHost *self;
  GError *error = NULL;

  self = g_new0 (CmacsLrgeditorHost, 1);
  self->editor = lrg_editor_new ();

  /* Everything the app attaches to "the" main context -- file monitors,
   * the log writer's flush, later the IPC server -- must land on cmacs's
   * context: that one is dispatched in every pselect, including the
   * accept-process-output loop libregnum.el's synchronous requests wait
   * in, and always under the waiting_for_input guard. */
  g_main_context_push_thread_default (cmacs_glib_get_context ());
  self->app = lrg_editor_app_new (self->editor);

  /* Same preferences file as the standalone `lrgeditor' unless told
   * otherwise: recent projects, layout and external-editor choice then
   * follow the user between the two. */
  if (!lrg_editor_app_load_settings (self->app, settings_path, &error))
    {
      g_main_context_pop_thread_default (cmacs_glib_get_context ());
      if (error_msg != NULL)
        *error_msg = g_strdup (error != NULL ? error->message
                                             : "could not load settings");
      g_clear_error (&error);
      cmacs_lrgeditor_host_free (self);
      return NULL;
    }

  self->changed_id = g_signal_connect (self->editor, "changed",
                                       G_CALLBACK (host_on_level_changed),
                                       self);
  self->replaced_id = g_signal_connect (self->editor, "level-replaced",
                                        G_CALLBACK (host_on_level_replaced),
                                        self);

  /* Somebody looks at this editor: without this it counts as headless,
   * and New, Open and Quit throw unsaved work away without asking. */
  lrg_editor_app_set_hosted (self->app, TRUE);
  lrg_editor_app_set_ray_tracing (self->app, ray_tracing);

  /* Every way to generate goes through these two: the socket, the script
   * console and cmacs-lrgeditor--dispatch.  The preference is the user's
   * and stays as it is.  */
  server = lrg_editor_app_get_server (self->app);
  lrg_editor_server_register_method (server, "generate.start",
                                     host_refuse_generate, NULL, NULL);
  lrg_editor_server_register_method (server, "generate.status",
                                     host_generate_status, NULL, NULL);
  self->handled_id = g_signal_connect (server, "handled",
                                       G_CALLBACK (host_on_handled), self);
  g_main_context_pop_thread_default (cmacs_glib_get_context ());

  self->pointer_x = -1.0f;
  self->pointer_y = -1.0f;
  self->level_changed = TRUE;
  host_reset_pending (self);
  host_touch (self);
  return self;
}

void
cmacs_lrgeditor_host_free (CmacsLrgeditorHost *self)
{
  if (self == NULL)
    return;
  self->wake = NULL;
  if (self->wake_source != NULL)
    {
      g_source_destroy (self->wake_source);
      g_clear_pointer (&self->wake_source, g_source_unref);
    }
  if (self->app != NULL)
    {
      if (self->handled_id != 0)
        g_signal_handler_disconnect (lrg_editor_app_get_server (self->app),
                                     self->handled_id);
      /* Ends a film drawn on the GPU and frees what is there, while the
       * context is current. */
      lrg_editor_app_set_hosted (self->app, FALSE);
    }
  if (self->editor != NULL)
    {
      if (self->changed_id != 0)
        g_signal_handler_disconnect (self->editor, self->changed_id);
      if (self->replaced_id != 0)
        g_signal_handler_disconnect (self->editor, self->replaced_id);
      /* Freeing the editor would wait for its threads, up to 20 s, and
       * under --gowl this thread is the desktop. */
      lrg_editor_job_abandon_all (self->editor);
    }
  /* The app before the editor it wraps: its panels and server hold
   * references into the editor's documents. */
  g_clear_object (&self->app);
  g_clear_object (&self->editor);
  g_free (self);
}

void
cmacs_lrgeditor_host_set_wake (CmacsLrgeditorHost *self,
                               CmacsLrgeditorWakeFunc wake, gpointer data)
{
  if (self == NULL)
    return;
  self->wake = wake;
  self->wake_data = data;
}

gpointer
cmacs_lrgeditor_host_get_editor (CmacsLrgeditorHost *self)
{
  return self != NULL ? self->editor : NULL;
}

static gboolean
host_fail (GError *error, const char *fallback, char **error_msg)
{
  if (error_msg != NULL)
    *error_msg = g_strdup (error != NULL ? error->message : fallback);
  g_clear_error (&error);
  return FALSE;
}

/* The libregnum project PATH belongs to: the nearest directory at or
 * above it holding a project.ryaml, or NULL.  (transfer full) */
static gchar *
host_find_project_dir (const char *path)
{
  g_autofree gchar *dir = g_file_test (path, G_FILE_TEST_IS_DIR)
                            ? g_strdup (path) : g_path_get_dirname (path);

  while (dir != NULL)
    {
      g_autofree gchar *manifest = g_build_filename (dir, "project.ryaml",
                                                     NULL);
      gchar *parent;

      if (g_file_test (manifest, G_FILE_TEST_IS_REGULAR))
        return g_steal_pointer (&dir);
      parent = g_path_get_dirname (dir);
      if (g_strcmp0 (parent, dir) == 0)
        {
          g_free (parent);
          break;
        }
      g_free (dir);
      dir = parent;
    }
  return NULL;
}

/* Open PATH the way the shell's own assets panel does on a double click
 * (lrg-editor-assets-panel.c open_entry), using only public API:
 *
 *   - a directory, or a project.ryaml, opens that project;
 *   - .rlevel / .rprefab open as the edited level;
 *   - .rseq opens in the sequencer panel;
 *   - every format a data editor handles (.rsong, .rmat, .rbt, .rparticles,
 *     ... -- lrg_editor_data_editor_can_open) opens in that editor's tab.
 *
 * A file inside a project that is not the open one opens that project
 * first, so its assets, scripts and settings resolve.  Anything else is
 * refused: the panel would hand it to the *external* editor, which is
 * this Emacs, and the caller visiting it here is already that. */
gboolean
cmacs_lrgeditor_host_open (CmacsLrgeditorHost *self, const char *path,
                           char **error_msg)
{
  GError *error = NULL;
  gboolean ok = FALSE;
  g_autofree gchar *project = NULL;
  g_autofree gchar *base = NULL;
  const gchar *open_dir;

  if (self == NULL || path == NULL)
    return host_fail (NULL, "no path", error_msg);
  base = g_path_get_basename (path);

  /* Opening a project starts file monitors: same context rule as _new. */
  g_main_context_push_thread_default (cmacs_glib_get_context ());

  if (g_file_test (path, G_FILE_TEST_IS_DIR)
      || g_strcmp0 (base, "project.ryaml") == 0)
    {
      project = g_file_test (path, G_FILE_TEST_IS_DIR)
                  ? g_strdup (path) : g_path_get_dirname (path);
      ok = lrg_editor_app_open_project (self->app, project, &error);
      goto done;
    }

  if (!cmacs_lrgeditor_host_can_open (path))
    {
      g_main_context_pop_thread_default (cmacs_glib_get_context ());
      return host_fail (NULL, "lrgeditor has no editor for this file",
                        error_msg);
    }

  /* Bring the file's project along when it is not the open one. */
  project = host_find_project_dir (path);
  open_dir = lrg_editor_app_get_project_dir (self->app);
  if (project != NULL && g_strcmp0 (project, open_dir) != 0
      && !lrg_editor_app_open_project (self->app, project, &error))
    goto done;

  if (g_str_has_suffix (path, ".rlevel") || g_str_has_suffix (path, ".rprefab"))
    ok = lrg_editor_app_open_level (self->app, path, &error);
  else if (g_str_has_suffix (path, ".rseq"))
    ok = lrg_editor_sequencer_panel_open_file (self->app, path, &error);
  else
    ok = lrg_editor_data_editor_open (self->app, path, &error) != NULL;

 done:
  g_main_context_pop_thread_default (cmacs_glib_get_context ());
  if (!ok)
    return host_fail (error, "could not open", error_msg);
  self->level_changed = TRUE;
  return TRUE;
}

/* TRUE if cmacs_lrgeditor_host_open() has an editor for the file PATH:
 * a level or prefab, a sequence, or a format a data editor handles. */
gboolean
cmacs_lrgeditor_host_can_open (const char *path)
{
  g_autofree gchar *base = NULL;

  if (path == NULL)
    return FALSE;
  base = g_path_get_basename (path);
  return g_strcmp0 (base, "project.ryaml") == 0
         || g_str_has_suffix (path, ".rlevel")
         || g_str_has_suffix (path, ".rprefab")
         || g_str_has_suffix (path, ".rseq")
         || lrg_editor_data_editor_can_open (path);
}

/* TRUE if cmacs_lrgeditor_host_open() of PATH replaces the level: PATH is
 * a project, a level or prefab, or a file of a project that is not open. */
gboolean
cmacs_lrgeditor_host_open_replaces (CmacsLrgeditorHost *self, const char *path)
{
  g_autofree gchar *base = NULL;
  g_autofree gchar *project = NULL;

  if (self == NULL || path == NULL)
    return FALSE;
  base = g_path_get_basename (path);
  if (g_file_test (path, G_FILE_TEST_IS_DIR)
      || g_strcmp0 (base, "project.ryaml") == 0
      || g_str_has_suffix (path, ".rlevel")
      || g_str_has_suffix (path, ".rprefab"))
    return TRUE;
  project = host_find_project_dir (path);
  return project != NULL
         && g_strcmp0 (project,
                       lrg_editor_app_get_project_dir (self->app)) != 0;
}

gboolean
cmacs_lrgeditor_host_new_project (CmacsLrgeditorHost *self, const char *dir,
                                  const char *name, char **error_msg)
{
  GError *error = NULL;

  if (self == NULL || dir == NULL)
    return host_fail (NULL, "no directory", error_msg);
  g_main_context_push_thread_default (cmacs_glib_get_context ());
  if (!lrg_editor_app_new_project (self->app, dir, name, &error))
    {
      g_main_context_pop_thread_default (cmacs_glib_get_context ());
      return host_fail (error, "could not create the project", error_msg);
    }
  g_main_context_pop_thread_default (cmacs_glib_get_context ());
  self->level_changed = TRUE;
  return TRUE;
}

gboolean
cmacs_lrgeditor_host_start_server (CmacsLrgeditorHost *self,
                                   const char *socket_path, char **error_msg)
{
  GError *error = NULL;

  if (self == NULL)
    return host_fail (NULL, "no editor", error_msg);
  /* Already serving: report success rather than binding twice. */
  if (cmacs_lrgeditor_host_socket_path (self) != NULL)
    return TRUE;
  /* The listening socket's source goes on cmacs's context (see _new). */
  g_main_context_push_thread_default (cmacs_glib_get_context ());
  if (!lrg_editor_app_start_server (self->app, socket_path, &error))
    {
      g_main_context_pop_thread_default (cmacs_glib_get_context ());
      return host_fail (error, "could not start the editor server", error_msg);
    }
  g_main_context_pop_thread_default (cmacs_glib_get_context ());
  return TRUE;
}

const char *
cmacs_lrgeditor_host_socket_path (CmacsLrgeditorHost *self)
{
  LrgEditorServer *server;

  if (self == NULL)
    return NULL;
  /* The server exists from construction; it has a socket path only
   * while it is listening. */
  server = lrg_editor_app_get_server (self->app);
  if (server == NULL)
    return NULL;
  return lrg_editor_server_get_socket_path (server);
}

char *
cmacs_lrgeditor_host_dispatch (CmacsLrgeditorHost *self, const char *line)
{
  char *reply;

  if (self == NULL || line == NULL)
    return NULL;
  /* Jobs report back, and monitors are made, on the thread's default
   * context: same rule as _new. */
  g_main_context_push_thread_default (cmacs_glib_get_context ());
  reply = lrg_editor_server_dispatch (lrg_editor_app_get_server (self->app),
                                      line);
  g_main_context_pop_thread_default (cmacs_glib_get_context ());
  return reply;
}

typedef struct
{
  CmacsLrgeditorReply reply;
  guint64             cookie;
} HostAsked;

static void
host_on_dispatched (GObject *source, GAsyncResult *result, gpointer data)
{
  g_autofree HostAsked *asked = data;
  g_autoptr(GError) error = NULL;
  g_autofree gchar *line
    = lrg_editor_server_dispatch_finish (LRG_EDITOR_SERVER (source), result,
                                         &error);

  asked->reply (asked->cookie, line,
                line != NULL ? NULL
                : error != NULL ? error->message : "no answer");
}

gboolean
cmacs_lrgeditor_host_dispatch_async (CmacsLrgeditorHost *self,
                                     const char *line,
                                     CmacsLrgeditorReply reply,
                                     guint64 cookie)
{
  HostAsked *asked;

  if (self == NULL || line == NULL)
    return FALSE;
  asked = g_new0 (HostAsked, 1);
  asked->reply = reply;
  asked->cookie = cookie;
  g_main_context_push_thread_default (cmacs_glib_get_context ());
  lrg_editor_server_dispatch_async (lrg_editor_app_get_server (self->app),
                                    line, NULL, host_on_dispatched, asked);
  g_main_context_pop_thread_default (cmacs_glib_get_context ());
  return TRUE;
}

/* ── Input ─────────────────────────────────────────────────────────── */

void
cmacs_lrgeditor_host_pointer (CmacsLrgeditorHost *self, double x, double y)
{
  if (self == NULL)
    return;
  self->pointer_x = (gfloat) x;
  self->pointer_y = (gfloat) y;
  self->pending.pointer_x = self->pointer_x;
  self->pending.pointer_y = self->pointer_y;
  host_touch (self);
}

void
cmacs_lrgeditor_host_button (CmacsLrgeditorHost *self, int button,
                             gboolean press, double x, double y)
{
  guint mask;

  if (self == NULL || button < 0 || button > 31)
    return;
  cmacs_lrgeditor_host_pointer (self, x, y);
  mask = LRG_CANVAS_BUTTON_MASK (button);
  /* Edges are recorded on the pending frame, so a click shorter than a
   * frame (a touchpad tap) still arrives as a press AND a release. */
  if (press)
    {
      self->buttons_down |= mask;
      self->pending.buttons_pressed |= mask;
    }
  else
    {
      self->buttons_down &= ~mask;
      self->pending.buttons_released |= mask;
    }
  self->pending.buttons_down = self->buttons_down | self->pending.buttons_pressed;
}

void
cmacs_lrgeditor_host_wheel (CmacsLrgeditorHost *self, double dx, double dy)
{
  if (self == NULL)
    return;
  self->pending.wheel_x += (gfloat) dx;
  self->pending.wheel_y += (gfloat) dy;
  host_touch (self);
}

void
cmacs_lrgeditor_host_set_modifiers (CmacsLrgeditorHost *self, guint mods)
{
  if (self == NULL)
    return;
  self->modifiers = mods & (CMACS_LRGEDITOR_MOD_SHIFT | CMACS_LRGEDITOR_MOD_CTRL
                            | CMACS_LRGEDITOR_MOD_ALT
                            | CMACS_LRGEDITOR_MOD_SUPER);
  self->pending.modifiers = (LrgInputModifiers) self->modifiers;
}

void
cmacs_lrgeditor_host_key (CmacsLrgeditorHost *self, int grl_key, int phase,
                          guint mods)
{
  if (self == NULL || grl_key <= 0)
    return;
  cmacs_lrgeditor_host_set_modifiers (self, mods);
  switch (phase)
    {
    case CMACS_LRGEDITOR_KEY_RELEASE:
      lrg_canvas_input_add_key_release (&self->pending, (GrlKey) grl_key);
      break;
    case CMACS_LRGEDITOR_KEY_REPEAT:
      lrg_canvas_input_add_key_repeat (&self->pending, (GrlKey) grl_key);
      break;
    default:
      lrg_canvas_input_add_key (&self->pending, (GrlKey) grl_key);
      break;
    }
  host_touch (self);
}

void
cmacs_lrgeditor_host_text (CmacsLrgeditorHost *self, const char *utf8)
{
  if (self == NULL || utf8 == NULL || *utf8 == '\0')
    return;
  lrg_canvas_input_add_text (&self->pending, utf8);
  host_touch (self);
}

void
cmacs_lrgeditor_host_release_all (CmacsLrgeditorHost *self)
{
  if (self == NULL)
    return;
  /* Focus left the editor: whatever was held is released, the same rule
   * the standalone window applies when GLFW stops reporting releases. */
  self->pending.buttons_released |= self->buttons_down;
  self->buttons_down = 0;
  self->pending.buttons_down = 0;
  self->modifiers = 0;
  self->pending.modifiers = 0;
}

/* ── Frames ────────────────────────────────────────────────────────── */

void
cmacs_lrgeditor_host_frame (CmacsLrgeditorHost *self, int width, int height)
{
  gint64 now;
  gdouble dt;

  if (self == NULL || width <= 0 || height <= 0)
    return;

  now = g_get_monotonic_time ();
  dt = self->last_frame_us > 0
         ? (gdouble) (now - self->last_frame_us) / G_USEC_PER_SEC
         : 1.0 / 60.0;
  if (dt > CMACS_LRGEDITOR_MAX_DT)
    dt = CMACS_LRGEDITOR_MAX_DT;
  self->last_frame_us = now;

  self->pending.delta_time = (gfloat) dt;
  self->pending.buttons_down |= self->buttons_down;
  /* A panel's button starts jobs and monitors from inside the frame: the
   * context rule of _new again.  Without it a job started by a click
   * finishes on the default context, which only a nested GTK loop runs. */
  g_main_context_push_thread_default (cmacs_glib_get_context ());
  lrg_editor_app_process_frame (self->app, &self->pending, width, height);
  g_main_context_pop_thread_default (cmacs_glib_get_context ());

  self->prev_buttons = self->buttons_down;
  host_reset_pending (self);
}

void
cmacs_lrgeditor_host_draw (CmacsLrgeditorHost *self)
{
  if (self == NULL)
    return;
  lrg_canvas_render (lrg_editor_app_get_canvas (self->app));
}

gboolean
cmacs_lrgeditor_host_take_level_changed (CmacsLrgeditorHost *self)
{
  gboolean changed;

  if (self == NULL)
    return FALSE;
  changed = self->level_changed;
  self->level_changed = FALSE;
  return changed;
}

/* ── State and actions ─────────────────────────────────────────────── */

gboolean
cmacs_lrgeditor_host_is_playing (CmacsLrgeditorHost *self)
{
  return self != NULL && lrg_editor_app_is_playing (self->app);
}

gboolean
cmacs_lrgeditor_host_should_quit (CmacsLrgeditorHost *self)
{
  return self != NULL && lrg_editor_app_should_quit (self->app);
}

char **
cmacs_lrgeditor_host_list_unsaved (CmacsLrgeditorHost *self, gboolean tabs)
{
  return self != NULL ? lrg_editor_app_list_unsaved (self->app, tabs) : NULL;
}

gboolean
cmacs_lrgeditor_host_needs_frame (CmacsLrgeditorHost *self)
{
  return self != NULL && lrg_editor_app_needs_frame (self->app);
}

void
cmacs_lrgeditor_host_idle (CmacsLrgeditorHost *self)
{
  gint64 now = g_get_monotonic_time ();

  if (self == NULL)
    return;
  if (self->last_frame_us > 0)
    lrg_editor_app_idle (self->app,
                         (gdouble) (now - self->last_frame_us)
                         / G_USEC_PER_SEC);
  self->last_frame_us = now;
}

const char *
cmacs_lrgeditor_asset_cache_configure (const char *directory, gboolean enabled,
                                       guint64 max_bytes)
{
  LrgAssetCache *cache;

  /* The default cache takes its directory from the environment, once,
   * when it is first asked for.  A user's own LRG_ASSET_CACHE wins. */
  if (directory != NULL && g_getenv ("LRG_ASSET_CACHE") == NULL)
    {
      g_setenv ("LRG_ASSET_CACHE", directory, TRUE);
      cache = lrg_asset_cache_get_default ();
      g_unsetenv ("LRG_ASSET_CACHE");
    }
  else
    cache = lrg_asset_cache_get_default ();
  /* LRG_ASSET_CACHE=off is not ours to undo.  */
  if (!enabled || g_strcmp0 (g_getenv ("LRG_ASSET_CACHE"), "off") != 0)
    lrg_asset_cache_set_enabled (cache, enabled);
  if (max_bytes > 0)
    g_object_set (cache, "max-size", max_bytes, NULL);
  return lrg_asset_cache_get_directory (cache);
}

gboolean
cmacs_lrgeditor_asset_cache_get (guint64 *max_bytes)
{
  LrgAssetCache *cache = lrg_asset_cache_get_default ();

  g_object_get (cache, "max-size", max_bytes, NULL);
  return lrg_asset_cache_get_enabled (cache);
}

gint64
cmacs_lrgeditor_host_last_input_us (CmacsLrgeditorHost *self)
{
  return self != NULL ? self->last_input_us : 0;
}

const char *
cmacs_lrgeditor_host_status (CmacsLrgeditorHost *self)
{
  return self != NULL ? lrg_editor_app_get_status (self->app) : NULL;
}

gboolean
cmacs_lrgeditor_host_activate_action (CmacsLrgeditorHost *self, const char *id)
{
  gboolean ok;

  if (self == NULL || id == NULL)
    return FALSE;
  g_main_context_push_thread_default (cmacs_glib_get_context ());
  ok = lrg_editor_app_activate_action (self->app, id);
  g_main_context_pop_thread_default (cmacs_glib_get_context ());
  host_touch (self);
  return ok;
}

char **
cmacs_lrgeditor_host_list_actions (CmacsLrgeditorHost *self)
{
  if (self == NULL)
    return NULL;
  return g_action_group_list_actions
           (G_ACTION_GROUP (lrg_editor_app_get_actions (self->app)));
}

#endif /* HAVE_CMACS_LIBREGNUM */
