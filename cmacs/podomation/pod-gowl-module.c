/* pod-gowl-module.c — Gowl PodModule for compositor automation
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * DUAL PodModule: compositor events as PodEventSource, compositor
 * commands as PodEventHandler (mirroring the gowl DEFUNs).
 *
 * Handler calls go to the cmacs_dispatch_gowl_* functions in
 * cmacs-eval-dispatch.c, or to a gowl DEFUN where there is none.  Both
 * belong on the main thread, so they run there while the rule waits
 * (cmacs-podomation.h).
 *
 * The compositor's signals come from its own thread, or from a DEFUN,
 * either way with the gowl lock held.  What an event says is taken down
 * there and fired from Emacs's loop.
 */

#include <config.h>

#if defined (HAVE_CMACS_PODOMATION) && defined (HAVE_CMACS_GOWL)

#include "pod-gowl-module.h"
#include "lisp.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-glib-loop.h"
#include "cmacs-gowl.h"
#include "cmacs-podomation.h"
#include <gowl.h>

/* ── Instance struct ───────────────────────────────────────────────── */

struct _PodGowlModule
{
  PodModule parent_instance;
  gboolean  started;
  /* The one the handlers below are connected to; weak, a gowl-stop may
     come first. */
  GowlCompositor *compositor;
  gulong    sig_client_added;
  gulong    sig_client_removed;
  gulong    sig_focus_changed;
};

/* ── Supported names ───────────────────────────────────────────────── */

static const gchar *source_events[] = {
  "on_client_map",
  "on_client_unmap",
  "on_focus_change",
  "on_tag_change",
  NULL
};

static const gchar *handler_funcs[] = {
  "list_clients",
  "focused_client",
  "find_client",
  "spawn",
  "list_monitors",
  "monitor_info",
  "monitor_modes",
  "set_monitor_mode",
  "set_monitor_position",
  "set_monitor_enabled",
  "set_monitor_scale",
  "set_monitor_transform",
  "view_tags",
  "set_mfact",
  "set_nmaster",
  "set_layout",
  "add_keybind",
  "list_keybinds",
  "add_rule",
  "list_rules",
  "lock",
  "unlock",
  "reload_config",
  "config_get",
  NULL
};

/* ── Signal callbacks ──────────────────────────────────────────────── */

typedef struct
{
  PodGowlModule *mod;		/* owned */
  const gchar   *event;		/* static */
  GVariant      *data;		/* owned */
} PendingEvent;

static void
pending_event_free (gpointer data)
{
  PendingEvent *ev = data;

  g_object_unref (ev->mod);
  g_variant_unref (ev->data);
  g_free (ev);
}

static gboolean
pending_event_fire (gpointer data)
{
  PendingEvent *ev = data;

  if (ev->mod->started)
    g_signal_emit_by_name (ev->mod, "event-fired", ev->event, ev->data);
  return G_SOURCE_REMOVE;
}

/* Fire EVENT about CLIENT (nullable) from MOD, soon, on the main thread.
   Called on whichever thread the compositor is on. */
static void
fire_client_event (PodGowlModule *mod, const gchar *event, GowlClient *client)
{
  const gchar *app_id = client ? gowl_client_get_app_id (client) : NULL;
  const gchar *title = client ? gowl_client_get_title (client) : NULL;
  gchar id_buf[32] = "";
  PendingEvent *ev;
  GVariantBuilder b;

  if (client != NULL)
    g_snprintf (id_buf, sizeof id_buf, "%u", gowl_client_get_id (client));

  g_variant_builder_init (&b, G_VARIANT_TYPE ("a{sv}"));
  /* An X11 window's class and title are whatever bytes it set. */
  g_variant_builder_add (&b, "{sv}", "app_id",
			 pod_variant_new_string_lossy (app_id ? app_id : ""));
  g_variant_builder_add (&b, "{sv}", "title",
			 pod_variant_new_string_lossy (title ? title : ""));
  g_variant_builder_add (&b, "{sv}", "client_id",
			 g_variant_new_string (id_buf));

  ev = g_new0 (PendingEvent, 1);
  ev->mod = g_object_ref (mod);
  ev->event = event;
  ev->data = g_variant_ref_sink (g_variant_builder_end (&b));
  cmacs_glib_invoke_on_main (pending_event_fire, ev, pending_event_free);
}

static void
on_client_added (GowlCompositor *compositor, GowlClient *client,
		 gpointer user_data)
{
  (void) compositor;
  fire_client_event (POD_GOWL_MODULE (user_data), "on_client_map", client);
}

static void
on_client_removed (GowlCompositor *compositor, GowlClient *client,
		   gpointer user_data)
{
  (void) compositor;
  fire_client_event (POD_GOWL_MODULE (user_data), "on_client_unmap", client);
}

static void
on_focus_changed (GowlCompositor *compositor, GowlClient *client,
		  gpointer user_data)
{
  (void) compositor;
  fire_client_event (POD_GOWL_MODULE (user_data), "on_focus_change", client);
}

/* ── PodEventSource interface ──────────────────────────────────────── */

static gboolean
gowl_source_start (PodEventSource *self, GMainContext *context,
		   GError **error)
{
  PodGowlModule *mod = POD_GOWL_MODULE (self);
  (void) context;
  (void) error;

  if (cmacs_gowl_compositor != NULL && !mod->started)
    {
      GowlCompositor *comp = cmacs_gowl_compositor;

      mod->compositor = comp;
      g_object_add_weak_pointer (G_OBJECT (comp),
				 (gpointer *) &mod->compositor);
      /* Under the lock, so that no signal is on its way meanwhile. */
      cmacs_gowl_lock ();
      mod->sig_client_added =
	g_signal_connect (comp, "client-added",
			  G_CALLBACK (on_client_added), mod);
      mod->sig_client_removed =
	g_signal_connect (comp, "client-removed",
			  G_CALLBACK (on_client_removed), mod);
      mod->sig_focus_changed =
	g_signal_connect (comp, "focus-changed",
			  G_CALLBACK (on_focus_changed), mod);
      cmacs_gowl_unlock ();
    }

  mod->started = TRUE;
  return TRUE;
}

static void
gowl_source_stop (PodEventSource *self)
{
  PodGowlModule *mod = POD_GOWL_MODULE (self);

  if (mod->compositor != NULL)
    {
      /* Once this has the lock, none of the handlers is running. */
      cmacs_gowl_lock ();
      g_clear_signal_handler (&mod->sig_client_added, mod->compositor);
      g_clear_signal_handler (&mod->sig_client_removed, mod->compositor);
      g_clear_signal_handler (&mod->sig_focus_changed, mod->compositor);
      cmacs_gowl_unlock ();
      g_object_remove_weak_pointer (G_OBJECT (mod->compositor),
				    (gpointer *) &mod->compositor);
    }

  mod->compositor = NULL;
  mod->sig_client_added = 0;
  mod->sig_client_removed = 0;
  mod->sig_focus_changed = 0;
  mod->started = FALSE;
}

static PodEventKind
gowl_source_get_event_kind (PodEventSource *self)
{
  (void) self;
  return POD_EVENT_KIND_CUSTOM;
}

static const gchar *const *
gowl_source_get_supported_events (PodEventSource *self)
{
  (void) self;
  return source_events;
}

static void
gowl_source_init (PodEventSourceInterface *iface)
{
  iface->start                = gowl_source_start;
  iface->stop                 = gowl_source_stop;
  iface->get_event_kind       = gowl_source_get_event_kind;
  iface->get_supported_events = gowl_source_get_supported_events;
}

/* ── Handler helpers ───────────────────────────────────────────────── */

static const gchar *
get_param_string (GVariant *params, gsize n)
{
  if (params == NULL)
    return NULL;
  if (g_variant_is_of_type (params, G_VARIANT_TYPE_STRING))
    return n == 0 ? g_variant_get_string (params, NULL) : NULL;
  if (g_variant_is_of_type (params, G_VARIANT_TYPE_TUPLE))
    {
      if (n >= g_variant_n_children (params))
	return NULL;
      GVariant *child = g_variant_get_child_value (params, n);
      const gchar *s = g_variant_get_string (child, NULL);
      g_variant_unref (child);
      return s;
    }
  return NULL;
}

/* Build an a{sv} result with a single "value" key. */
static GVariant *
make_string_result (const gchar *value)
{
  GVariantBuilder rb;
  g_variant_builder_init (&rb, G_VARIANT_TYPE ("a{sv}"));
  g_variant_builder_add (&rb, "{sv}", "value",
			 pod_variant_new_string_lossy (value ? value : ""));
  return g_variant_builder_end (&rb);
}

/* Whole numbers from the parameters FROM..FROM+N-1 into OUT; FALSE if one
   is missing or is not a number. */
static gboolean
get_param_ints (GVariant *params, gsize from, gint *out, gsize n)
{
  gsize i;

  for (i = 0; i < n; i++)
    {
      const gchar *s = get_param_string (params, from + i);
      gint64 v;

      if (s == NULL
	  || !g_ascii_string_to_signed (s, 10, G_MININT, G_MAXINT, &v, NULL))
	return FALSE;
      out[i] = (gint) v;
    }
  return TRUE;
}

/* "true", "1", "on", "yes", "t" and their opposites. */
static gboolean
parse_bool (const gchar *s, gboolean *out)
{
  static const gchar *const yes[] = { "true", "1", "on", "yes", "t", NULL };
  static const gchar *const no[] = { "false", "0", "off", "no", "nil", NULL };
  g_autofree gchar *low = s != NULL ? g_ascii_strdown (s, -1) : NULL;

  if (low == NULL)
    return FALSE;
  *out = g_strv_contains (yes, low);
  return *out || g_strv_contains (no, low);
}

/* NULL for an empty string: "" is what an optional parameter that was not
   given arrives as. */
static const gchar *
none_if_empty (const gchar *s)
{
  return s != NULL && *s != '\0' ? s : NULL;
}

/* ── PodEventHandler interface ─────────────────────────────────────── */

/* Every handler.  Runs on the main thread, on its own stack:
   `cmacs_podomation_handle' sees to that. */
static gboolean
gowl_handle_on_main (const gchar *event_name, GVariant *params,
		     GVariant **result)
{
  GError *error = NULL;
  gchar *res = NULL;

  if (g_strcmp0 (event_name, "list_clients") == 0)
    {
      res = cmacs_dispatch_gowl_list_clients (&error);
    }
  else if (g_strcmp0 (event_name, "focused_client") == 0)
    {
      res = cmacs_dispatch_gowl_focused_client (&error);
    }
  else if (g_strcmp0 (event_name, "find_client") == 0)
    {
      const gchar *pattern = get_param_string (params, 0);
      const gchar *by = get_param_string (params, 1);
      if (pattern == NULL)
	return FALSE;
      res = cmacs_dispatch_gowl_find_client (pattern,
					     by ? by : "app-id",
					     &error);
    }
  else if (g_strcmp0 (event_name, "spawn") == 0)
    {
      const gchar *cmd = get_param_string (params, 0);
      if (cmd == NULL)
	return FALSE;
      res = cmacs_dispatch_gowl_spawn (cmd, &error);
    }
  else if (g_strcmp0 (event_name, "list_monitors") == 0)
    {
      res = cmacs_dispatch_gowl_list_monitors (&error);
    }
  else if (g_strcmp0 (event_name, "monitor_info") == 0)
    {
      const gchar *name = get_param_string (params, 0);
      if (name == NULL)
	return FALSE;
      res = cmacs_dispatch_gowl_monitor_info (name, &error);
    }
  else if (g_strcmp0 (event_name, "monitor_modes") == 0)
    {
      const gchar *name = get_param_string (params, 0);
      if (name == NULL)
	return FALSE;
      res = cmacs_dispatch_gowl_monitor_modes (name, &error);
    }
  else if (g_strcmp0 (event_name, "view_tags") == 0)
    {
      const gchar *tags_str = get_param_string (params, 0);
      if (tags_str == NULL)
	return FALSE;
      guint32 tagmask = (guint32) g_ascii_strtoull (tags_str, NULL, 10);
      res = cmacs_dispatch_gowl_view_tags (tagmask, &error);
    }
  else if (g_strcmp0 (event_name, "set_mfact") == 0)
    {
      const gchar *mf = get_param_string (params, 0);
      if (mf == NULL)
	return FALSE;
      res = cmacs_dispatch_gowl_set_mfact (g_ascii_strtod (mf, NULL),
					   &error);
    }
  else if (g_strcmp0 (event_name, "set_nmaster") == 0)
    {
      const gchar *n = get_param_string (params, 0);
      if (n == NULL)
	return FALSE;
      res = cmacs_dispatch_gowl_set_nmaster (
	      (gint) g_ascii_strtoll (n, NULL, 10), &error);
    }
  else if (g_strcmp0 (event_name, "set_layout") == 0)
    {
      /* set_layout (LAYOUT): on the focused monitor, by the DEFUN. */
      const gchar *layout = get_param_string (params, 0);
      g_autofree gchar *esc = cmacs_dispatch_lisp_escape (layout);
      g_autofree gchar *expr = NULL;

      if (layout == NULL)
	return FALSE;
      expr = g_strdup_printf ("(gowl-set-layout \"%s\")", esc);
      res = cmacs_dispatch_eval (expr, &error);
      if (g_strcmp0 (res, "nil") == 0)
	{
	  g_warning ("gowl: set_layout: no layout is called '%s'", layout);
	  g_free (res);
	  return FALSE;
	}
    }
  else if (g_strcmp0 (event_name, "set_monitor_mode") == 0)
    {
      /* set_monitor_mode (NAME, WIDTH, HEIGHT [, REFRESH_MHZ]) */
      const gchar *name = get_param_string (params, 0);
      gint size[2], refresh = 0;

      if (name == NULL || !get_param_ints (params, 1, size, 2)
	  || (none_if_empty (get_param_string (params, 3)) != NULL
	      && !get_param_ints (params, 3, &refresh, 1)))
	return FALSE;
      res = cmacs_dispatch_gowl_set_monitor_mode (name, size[0], size[1],
						  refresh, &error);
    }
  else if (g_strcmp0 (event_name, "set_monitor_position") == 0)
    {
      /* set_monitor_position (NAME, X, Y) */
      const gchar *name = get_param_string (params, 0);
      gint at[2];

      if (name == NULL || !get_param_ints (params, 1, at, 2))
	return FALSE;
      res = cmacs_dispatch_gowl_set_monitor_pos (name, at[0], at[1], &error);
    }
  else if (g_strcmp0 (event_name, "set_monitor_enabled") == 0)
    {
      /* set_monitor_enabled (NAME, true|false) */
      const gchar *name = get_param_string (params, 0);
      gboolean on;

      if (name == NULL || !parse_bool (get_param_string (params, 1), &on))
	return FALSE;
      res = cmacs_dispatch_gowl_set_monitor_enabled (name, on, &error);
    }
  else if (g_strcmp0 (event_name, "set_monitor_scale") == 0)
    {
      /* set_monitor_scale (NAME, SCALE) */
      const gchar *name = get_param_string (params, 0);
      const gchar *scale = get_param_string (params, 1);
      gchar *end = NULL;
      gdouble v;

      if (name == NULL || scale == NULL)
	return FALSE;
      v = g_ascii_strtod (scale, &end);
      if (end == scale || *end != '\0')
	return FALSE;
      res = cmacs_dispatch_gowl_set_monitor_scale (name, v, &error);
    }
  else if (g_strcmp0 (event_name, "set_monitor_transform") == 0)
    {
      /* set_monitor_transform (NAME, 0..7) */
      const gchar *name = get_param_string (params, 0);
      gint xform;

      if (name == NULL || !get_param_ints (params, 1, &xform, 1))
	return FALSE;
      res = cmacs_dispatch_gowl_set_monitor_transform (name, xform, &error);
    }
  else if (g_strcmp0 (event_name, "add_rule") == 0)
    {
      /* add_rule (APP_ID, TITLE [, TAGS, FLOATING, MONITOR]) */
      const gchar *app_id = none_if_empty (get_param_string (params, 0));
      const gchar *title = none_if_empty (get_param_string (params, 1));
      const gchar *floats = none_if_empty (get_param_string (params, 3));
      gint tags = 0, monitor = -1;
      gboolean floating = FALSE;

      if ((app_id == NULL && title == NULL)
	  || (none_if_empty (get_param_string (params, 2)) != NULL
	      && !get_param_ints (params, 2, &tags, 1))
	  || (floats != NULL && !parse_bool (floats, &floating))
	  || (none_if_empty (get_param_string (params, 4)) != NULL
	      && !get_param_ints (params, 4, &monitor, 1)))
	return FALSE;
      res = cmacs_dispatch_gowl_add_rule (app_id, title, (guint32) tags,
					  floating, monitor, &error);
    }
  else if (g_strcmp0 (event_name, "list_rules") == 0)
    {
      /* JSON, like the other lists. */
      res = cmacs_dispatch_eval_string
	("(progn (require 'json) (json-encode (vconcat (gowl-list-rules))))",
	 &error);
    }
  else if (g_strcmp0 (event_name, "add_keybind") == 0)
    {
      const gchar *key = get_param_string (params, 0);
      const gchar *action_str = get_param_string (params, 1);
      const gchar *arg = get_param_string (params, 2);
      /* Optional fourth positional param: the bind's description.
	 Absent in every rule written before it existed, which
	 get_param_string reports as NULL. */
      const gchar *desc = get_param_string (params, 3);
      if (key == NULL || action_str == NULL)
	return FALSE;
      gint action = (gint) g_ascii_strtoll (action_str, NULL, 10);
      res = cmacs_dispatch_gowl_add_keybind (key, action,
					     arg ? arg : "", desc, &error);
    }
  else if (g_strcmp0 (event_name, "list_keybinds") == 0)
    {
      res = cmacs_dispatch_gowl_list_keybinds (&error);
    }
  else if (g_strcmp0 (event_name, "lock") == 0)
    {
      res = cmacs_dispatch_gowl_lock (&error);
    }
  else if (g_strcmp0 (event_name, "unlock") == 0)
    {
      res = cmacs_dispatch_gowl_unlock (&error);
    }
  else if (g_strcmp0 (event_name, "reload_config") == 0)
    {
      res = cmacs_dispatch_gowl_reload_config (&error);
    }
  else if (g_strcmp0 (event_name, "config_get") == 0)
    {
      const gchar *prop = get_param_string (params, 0);
      if (prop == NULL)
	return FALSE;
      res = cmacs_dispatch_gowl_config_get (prop, &error);
    }
  else
    {
      return FALSE;
    }

  if (error != NULL)
    {
      g_warning ("gowl: %s: %s", event_name, error->message);
      g_free (res);
      g_error_free (error);
      return FALSE;
    }

  if (result != NULL && res != NULL)
    *result = make_string_result (res);
  g_free (res);
  return TRUE;
}

static gboolean
gowl_handle_event (PodEventHandler *handler,
		   const gchar     *event_name,
		   GVariant        *event_data,
		   GVariant        *params,
		   GVariant       **result)
{
  (void) handler;
  (void) event_data;

  if (result != NULL)
    *result = NULL;
  return cmacs_podomation_handle (gowl_handle_on_main, event_name, params,
				  result);
}

static void
gowl_handle_event_async (PodEventHandler     *handler,
			 const gchar         *event_name,
			 GVariant            *event_data,
			 GVariant            *params,
			 GCancellable        *cancellable,
			 GAsyncReadyCallback  callback,
			 gpointer             user_data)
{
  cmacs_podomation_handle_async (handler, gowl_handle_on_main, event_name,
				 event_data, params, cancellable, callback,
				 user_data);
}

static const gchar *const *
gowl_handler_get_supported (PodEventHandler *self)
{
  (void) self;
  return handler_funcs;
}

static void
gowl_handler_init (PodEventHandlerInterface *iface)
{
  iface->handle_event           = gowl_handle_event;
  iface->handle_event_async     = gowl_handle_event_async;
  iface->get_supported_handlers = gowl_handler_get_supported;
}

/* ── GObject boilerplate ───────────────────────────────────────────── */

G_DEFINE_FINAL_TYPE_WITH_CODE (PodGowlModule, pod_gowl_module,
			       POD_TYPE_MODULE,
  G_IMPLEMENT_INTERFACE (POD_TYPE_EVENT_SOURCE, gowl_source_init)
  G_IMPLEMENT_INTERFACE (POD_TYPE_EVENT_HANDLER, gowl_handler_init))

static const gchar *
gowl_get_name (PodModule *self)
{
  (void) self;
  return "gowl";
}

static const gchar *
gowl_get_description (PodModule *self)
{
  (void) self;
  return "Gowl Wayland compositor automation";
}

static gboolean
gowl_activate (PodModule *self)
{
  (void) self;
  return TRUE;
}

static void
gowl_deactivate (PodModule *self)
{
  gowl_source_stop (POD_EVENT_SOURCE (self));
}

static void
pod_gowl_module_class_init (PodGowlModuleClass *klass)
{
  PodModuleClass *mc = POD_MODULE_CLASS (klass);
  mc->get_name        = gowl_get_name;
  mc->get_description = gowl_get_description;
  mc->activate        = gowl_activate;
  mc->deactivate      = gowl_deactivate;
}

static void
pod_gowl_module_init (PodGowlModule *self)
{
  self->started = FALSE;
  self->sig_client_added = 0;
  self->sig_client_removed = 0;
  self->sig_focus_changed = 0;
}

PodModule *
pod_gowl_module_new (void)
{
  return g_object_new (POD_TYPE_GOWL_MODULE, NULL);
}

#endif /* HAVE_CMACS_PODOMATION && HAVE_CMACS_GOWL */
