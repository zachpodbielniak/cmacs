/* pod-cmacs-libreclaw-module.c — Podomation bridge for libreclaw
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * DUAL PodModule: implements PodEventSource (for event emission) and
 * PodEventHandler (for action dispatch).  Registered on cmacs's
 * shared PodEngine at `cmacs-libreclaw-start' time.
 *
 * See cmacs/podomation/pod-cmacs-module.c for the template this
 * module follows.  The podomation module API is structured around:
 *
 *   - PodModuleClass  : get_name, get_description, activate, deactivate
 *   - PodEventSource  : emit events via g_signal_emit on module
 *   - PodEventHandler : handle_event, get_supported_handlers
 *
 * Events come from cmacs-libreclaw-room.c, which is connected to
 * libreclaw's own signals and calls pod_cmacs_libreclaw_module_emit(). */

#include <config.h>

#ifdef HAVE_CMACS_LIBRECLAW

#include <libreclaw.h>
#include <podomation.h>

#include "cmacs-libreclaw.h"
#include "cmacs-podomation.h"
#include "pod-cmacs-libreclaw-module.h"

/* ── Type boilerplate ─────────────────────────────────────────────── */

#define POD_TYPE_CMACS_LIBRECLAW_MODULE \
  (pod_cmacs_libreclaw_module_get_type ())

G_DECLARE_FINAL_TYPE (PodCmacsLibreclawModule,
                      pod_cmacs_libreclaw_module,
                      POD, CMACS_LIBRECLAW_MODULE,
                      PodModule)

struct _PodCmacsLibreclawModule {
  PodModule parent_instance;
  gboolean  started;
};

/* The started instances.  `pod lc = cmacs_libreclaw->new()' makes one,
   and the engine listens to that, not to the template the manager holds.
   Main thread only; borrowed, a stopped one takes itself off. */
static GPtrArray *live_sources = NULL;

static void cmls_source_init  (PodEventSourceInterface  *iface);
static void cmls_handler_init (PodEventHandlerInterface *iface);

G_DEFINE_FINAL_TYPE_WITH_CODE (PodCmacsLibreclawModule,
                               pod_cmacs_libreclaw_module,
                               POD_TYPE_MODULE,
  G_IMPLEMENT_INTERFACE (POD_TYPE_EVENT_SOURCE,  cmls_source_init)
  G_IMPLEMENT_INTERFACE (POD_TYPE_EVENT_HANDLER, cmls_handler_init))

/* ── Event and handler name tables ────────────────────────────────── */

static const gchar *const source_events[] = {
  "on_cm_lc_message",
  "on_cm_lc_response",
  "on_cm_lc_response_failed",
  "on_cm_lc_channel_connected",
  "on_cm_lc_channel_disconnected",
  "on_cm_lc_channel_error",
  "on_cm_lc_session_created",
  "on_cm_lc_session_destroyed",
  NULL
};

static const gchar *const handler_funcs[] = {
  "send_message",
  "join_room",
  "leave_room",
  NULL
};

/* ── PodEventSource interface ─────────────────────────────────────── */

static const gchar *const *
cmls_source_get_supported (PodEventSource *self)
{
  (void) self;
  return source_events;
}

static PodEventKind
cmls_source_get_event_kind (PodEventSource *self)
{
  (void) self;
  return POD_EVENT_KIND_CUSTOM;
}

static gboolean
cmls_source_start (PodEventSource *self,
                   GMainContext   *context,
                   GError        **error)
{
  PodCmacsLibreclawModule *mod = POD_CMACS_LIBRECLAW_MODULE (self);

  (void) context;
  (void) error;
  if (!mod->started)
    {
      if (live_sources == NULL)
        live_sources = g_ptr_array_new ();
      g_ptr_array_add (live_sources, mod);
    }
  mod->started = TRUE;
  return TRUE;
}

static void
cmls_source_stop (PodEventSource *self)
{
  PodCmacsLibreclawModule *mod = POD_CMACS_LIBRECLAW_MODULE (self);

  if (mod->started)
    g_ptr_array_remove (live_sources, mod);
  mod->started = FALSE;
}

void
pod_cmacs_libreclaw_module_emit (const gchar *event_name, GVariant *event_data)
{
  g_autoptr (GPtrArray) sources = NULL;
  guint i;

  g_variant_ref_sink (event_data);
  if (live_sources != NULL && live_sources->len > 0)
    {
      /* A rule may declare a pod, or stop the engine. */
      sources = g_ptr_array_new_with_free_func (g_object_unref);
      for (i = 0; i < live_sources->len; i++)
        g_ptr_array_add (sources,
                         g_object_ref (g_ptr_array_index (live_sources, i)));
      for (i = 0; i < sources->len; i++)
        if (POD_CMACS_LIBRECLAW_MODULE (g_ptr_array_index (sources, i))->started)
          g_signal_emit_by_name (g_ptr_array_index (sources, i),
                                 "event-fired", event_name, event_data);
    }
  g_variant_unref (event_data);
}

static void
cmls_source_init (PodEventSourceInterface *iface)
{
  iface->start                = cmls_source_start;
  iface->stop                 = cmls_source_stop;
  iface->get_event_kind       = cmls_source_get_event_kind;
  iface->get_supported_events = cmls_source_get_supported;
}

/* ── PodEventHandler interface ────────────────────────────────────── */

static const gchar *const *
cmls_handler_get_supported (PodEventHandler *self)
{
  (void) self;
  return handler_funcs;
}

/* What `send_message' takes, in order: the engine passes a tuple, and
   asks for the names when a rule gives its arguments by name.  */
static const PodHandlerParamInfo send_message_params[] = {
  { "channel", "string", "Id of the channel to send on", TRUE },
  { "room",    "string", "Room to send to",              TRUE },
  { "body",    "string", "Text of the message",          TRUE },
};

/* `join_room' and `leave_room'.  */
static const PodHandlerParamInfo membership_params[] = {
  { "channel", "string", "Id of the Matrix channel", TRUE },
  { "room",    "string", "Id of the room; its alias will do to join", TRUE },
};

static const PodHandlerParamInfo *
cmls_handler_get_params (PodEventHandler *self, const gchar *handler_name,
                         guint *n_params)
{
  (void) self;
  if (g_strcmp0 (handler_name, "send_message") == 0)
    {
      *n_params = G_N_ELEMENTS (send_message_params);
      return send_message_params;
    }
  if (g_strcmp0 (handler_name, "join_room") == 0
      || g_strcmp0 (handler_name, "leave_room") == 0)
    {
      *n_params = G_N_ELEMENTS (membership_params);
      return membership_params;
    }
  *n_params = 0;
  return NULL;
}

/* What rules sent and has not been reported yet, one string a message.
   A rule on `on_cm_lc_response' that sends would otherwise hear of its
   own message, and send, for ever.  Main thread only. */
static GPtrArray *rule_sends = NULL;

static gchar *
send_key (const gchar *channel, const gchar *room, const gchar *body)
{
  return g_strjoin ("\n", channel ? channel : "", room ? room : "",
                    body ? body : "", NULL);
}

gboolean
pod_cmacs_libreclaw_module_sent_by_rule (const gchar *channel,
                                         const gchar *room,
                                         const gchar *body)
{
  g_autofree gchar *key = send_key (channel, room, body);
  guint i;

  if (rule_sends == NULL
      || !g_ptr_array_find_with_equal_func (rule_sends, key, g_str_equal, &i))
    return FALSE;
  g_ptr_array_remove_index (rule_sends, i);
  return TRUE;
}

void
pod_cmacs_libreclaw_module_forget_sends (void)
{
  g_clear_pointer (&rule_sends, g_ptr_array_unref);
}

/* The channel of APP called ID, or NULL.  Borrowed.  */
static LcChannel *
find_channel (LcApp *app, const gchar *id)
{
  LcChannelManager *mgr = lc_app_get_channel_manager (app);
  GList *channels, *l;
  LcChannel *ch = NULL;

  if (mgr == NULL)
    return NULL;
  channels = lc_channel_manager_list_channels (mgr);
  for (l = channels; l != NULL && ch == NULL; l = l->next)
    if (g_strcmp0 (lc_channel_get_id (l->data), id) == 0)
      ch = l->data;
  g_list_free (channels);
  return ch;
}

/* `join_room' and `leave_room'.  True once the homeserver was asked; a
   refusal later is a warning, and `cmacs-libreclaw-membership-functions'. */
static gboolean
cmls_membership (LcApp *app, GVariant *params, gboolean join)
{
  const gchar *channel, *room;
  g_autoptr (GError) error = NULL;
  LcChannel *ch;

  if (!g_variant_is_of_type (params, G_VARIANT_TYPE ("(ss)")))
    {
      g_warning ("cmacs_libreclaw: '%s' takes a channel and a room",
                 join ? "join_room" : "leave_room");
      return FALSE;
    }
  g_variant_get (params, "(&s&s)", &channel, &room);
  ch = find_channel (app, channel);
  if (ch == NULL)
    {
      g_warning ("cmacs_libreclaw: no channel '%s'", channel);
      return FALSE;
    }
  if (!cmacs_libreclaw_room_set_membership (ch, room, join, &error))
    {
      g_warning ("cmacs_libreclaw: %s", error->message);
      return FALSE;
    }
  return TRUE;
}

/* The work of a handler, from Emacs's own loop: the LcApp, its channels
   and their list belong to the main thread, and the app may be stopped
   there at any moment.  That is also why it is asked for here and not
   remembered by the module.  */
static gboolean
cmls_handle_on_main (const gchar *event_name, GVariant *params,
                     GVariant **result)
{
  LcApp *app = cmacs_libreclaw_get_app ();
  const gchar *channel, *room, *body;
  LcChannel *ch;
  LcOutboundMessage *msg;

  (void) result;

  if (app == NULL || params == NULL)
    {
      g_warning ("cmacs_libreclaw: '%s' needs %s", event_name,
                 app == NULL ? "libreclaw running" : "arguments");
      return FALSE;
    }
  if (g_strcmp0 (event_name, "join_room") == 0)
    return cmls_membership (app, params, TRUE);
  if (g_strcmp0 (event_name, "leave_room") == 0)
    return cmls_membership (app, params, FALSE);
  if (g_strcmp0 (event_name, "send_message") != 0
      || !g_variant_is_of_type (params, G_VARIANT_TYPE ("(sss)")))
    return FALSE;
  g_variant_get (params, "(&s&s&s)", &channel, &room, &body);

  ch = find_channel (app, channel);
  if (ch == NULL)
    return FALSE;

  if (rule_sends == NULL)
    rule_sends = g_ptr_array_new_with_free_func (g_free);
  g_ptr_array_add (rule_sends, send_key (channel, room, body));
  msg = lc_outbound_message_new (channel, room, NULL, body, NULL, NULL);
  lc_channel_send_message_async (ch, msg, NULL, NULL, NULL);
  lc_outbound_message_free (msg);
  return TRUE;
}

/* The engine calls these on a worker thread or on a stack of its own
   making; cmacs-podomation.h says why neither will do.  */
static gboolean
cmls_handle_event (PodEventHandler  *self,
                   const gchar      *event_name,
                   GVariant         *event_data,
                   GVariant         *params,
                   GVariant        **result)
{
  (void) self;
  (void) event_data;

  if (result != NULL)
    *result = NULL;
  return cmacs_podomation_handle (cmls_handle_on_main, event_name, params,
                                  result);
}

static void
cmls_handle_event_async (PodEventHandler     *self,
                         const gchar         *event_name,
                         GVariant            *event_data,
                         GVariant            *params,
                         GCancellable        *cancellable,
                         GAsyncReadyCallback  callback,
                         gpointer             user_data)
{
  cmacs_podomation_handle_async (self, cmls_handle_on_main, event_name,
                                 event_data, params, cancellable, callback,
                                 user_data);
}

static void
cmls_handler_init (PodEventHandlerInterface *iface)
{
  iface->handle_event           = cmls_handle_event;
  iface->handle_event_async     = cmls_handle_event_async;
  iface->get_handler_params     = cmls_handler_get_params;
  iface->get_supported_handlers = cmls_handler_get_supported;
}

/* ── PodModuleClass vtable ────────────────────────────────────────── */

static const gchar *
cmls_get_name (PodModule *self)
{
  (void) self;
  return "cmacs_libreclaw";
}

static const gchar *
cmls_get_description (PodModule *self)
{
  (void) self;
  return "cmacs ↔ libreclaw chat bridge";
}

static gboolean
cmls_activate (PodModule *self)
{
  (void) self;
  return TRUE;
}

static void
cmls_deactivate (PodModule *self)
{
  (void) self;
}

static void
pod_cmacs_libreclaw_module_class_init (PodCmacsLibreclawModuleClass *klass)
{
  PodModuleClass *mc = POD_MODULE_CLASS (klass);
  mc->get_name        = cmls_get_name;
  mc->get_description = cmls_get_description;
  mc->activate        = cmls_activate;
  mc->deactivate      = cmls_deactivate;
}

static void
pod_cmacs_libreclaw_module_init (PodCmacsLibreclawModule *self)
{
  self->started = FALSE;
}

/* ── Public API ────────────────────────────────────────────────────── */

PodModule *
pod_cmacs_libreclaw_module_new (void)
{
  return POD_MODULE (g_object_new (POD_TYPE_CMACS_LIBRECLAW_MODULE, NULL));
}

#endif /* HAVE_CMACS_LIBRECLAW */
