/* cmacs-libreclaw-room.c — Room/buffer signal bridging
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Connects libreclaw's LcChannelManager / LcSessionManager signals
 * into Elisp dispatch symbols.  Each handler marshals its arguments
 * via cmacs-libreclaw-marshal.c and then calls
 * cmacs_libreclaw_dispatch_to_lisp(), which wraps the eval in the
 * `waiting_for_input' clear/restore guard required for safe Lisp
 * eval from a GLib callback (see cmacs/glib/cmacs-glib-loop.c).
 *
 * The C side does NOT manage per-room buffer state — that all lives
 * in Elisp via `cmacs-libreclaw-rooms-alist' and `defvar-local'
 * buffer fields.  C only fires the dispatch; Elisp decides what to
 * do with the payload. */

#include <config.h>

#ifdef HAVE_CMACS_LIBRECLAW

#include <libreclaw.h>
#include <glib.h>
#include <json-glib/json-glib.h>
#include <libsoup/soup.h>
#include <yaml-glib.h>

#include "lisp.h"
#include "cmacs-libreclaw.h"
#ifdef HAVE_CMACS_PODOMATION
#include "pod-cmacs-libreclaw-module.h"
#endif

/* Rooms joined from here; see `Joining and leaving' below.  Main thread
 * only. */
static GHashTable *joined_rooms = NULL;

/* Tell podomation's rules.  The arguments after EVENT are pairs of a name
 * and a string, which may be NULL, and end with a NULL name.  TIMESTAMP
 * goes along unless it is negative.
 *
 * Told before Emacs is: a Lisp handler may stop the app and with it what
 * the strings belong to. */
static void G_GNUC_NULL_TERMINATED
tell_rules (gint64 timestamp, const gchar *event, ...)
{
#ifdef HAVE_CMACS_PODOMATION
  GVariantBuilder builder;
  const gchar *name;
  va_list ap;

  g_variant_builder_init (&builder, G_VARIANT_TYPE_VARDICT);
  va_start (ap, event);
  while ((name = va_arg (ap, const gchar *)) != NULL)
    {
      const gchar *value = va_arg (ap, const gchar *);
      /* A channel passes on what it was sent. */
      g_autofree gchar *utf8 = g_utf8_make_valid (value ? value : "", -1);

      g_variant_builder_add (&builder, "{sv}", name,
                             g_variant_new_string (utf8));
    }
  va_end (ap);
  if (timestamp >= 0)
    g_variant_builder_add (&builder, "{sv}", "timestamp",
                           g_variant_new_int64 (timestamp));
  pod_cmacs_libreclaw_module_emit (event, g_variant_builder_end (&builder));
#else
  (void) timestamp;
  (void) event;
#endif
}

/* Produce a Lisp-string literal for a possibly-NULL C string. */
static gchar *
qstr (const char *s)
{
  GString *out;
  const char *p;

  if (s == NULL)
    return g_strdup ("nil");
  out = g_string_new ("\"");
  for (p = s; *p != '\0'; p++)
    {
      if (*p == '"' || *p == '\\')
        g_string_append_c (out, '\\');
      g_string_append_c (out, *p);
    }
  g_string_append_c (out, '"');
  return g_string_free (out, FALSE);
}

/* Format an LcInboundMessage as a Lisp plist literal suitable for
 * inlining into an expression string. */
static gchar *
inbound_to_expr (const LcInboundMessage *msg)
{
  g_autofree gchar *ch = NULL;
  g_autofree gchar *sid = NULL;
  g_autofree gchar *sn = NULL;
  g_autofree gchar *rid = NULL;
  g_autofree gchar *tid = NULL;
  g_autofree gchar *body = NULL;

  if (msg == NULL)
    return g_strdup ("nil");

  ch   = qstr (lc_inbound_message_get_channel_id (msg));
  sid  = qstr (lc_inbound_message_get_sender_id (msg));
  sn   = qstr (lc_inbound_message_get_sender_name (msg));
  rid  = qstr (lc_inbound_message_get_room_id (msg));
  tid  = qstr (lc_inbound_message_get_thread_id (msg));
  body = qstr (lc_inbound_message_get_body (msg));

  return g_strdup_printf (
      "(list :channel-id %s :sender-id %s :sender-name %s "
      ":room-id %s :thread-id %s :body %s :timestamp %" G_GINT64_FORMAT ")",
      ch, sid, sn, rid, tid, body,
      (gint64) lc_inbound_message_get_timestamp (msg));
}

/* ── Tracked signal handler IDs ────────────────────────────────────── */

typedef struct {
  gulong message_received;
  gulong channel_registered;
  gulong session_created;
  gulong session_removed;
} RoomSignals;

static RoomSignals g_room_signals = { 0, 0, 0, 0 };

/* Per-channel signal handler IDs (for connection-changed/error). */
static GHashTable *g_per_channel_signals = NULL;  /* LcChannel* -> GArray of gulong */

/* ── GLib signal handlers ──────────────────────────────────────────── */

static void
on_message_received_cb (LcChannelManager *mgr,
                        LcChannel        *channel,
                        LcInboundMessage *msg,
                        gpointer          user_data)
{
  g_autofree gchar *chan_q = NULL;
  g_autofree gchar *room_q = NULL;
  g_autofree gchar *plist  = NULL;
  g_autofree gchar *expr   = NULL;

  (void)mgr;
  (void)user_data;

  if (msg == NULL)
    return;

  tell_rules (MAX (lc_inbound_message_get_timestamp (msg), 0),
              "on_cm_lc_message",
              "channel",   lc_channel_get_id (channel),
              "room",      lc_inbound_message_get_room_id (msg),
              "thread",    lc_inbound_message_get_thread_id (msg),
              "sender_id", lc_inbound_message_get_sender_id (msg),
              "sender",    lc_inbound_message_get_sender_name (msg),
              "body",      lc_inbound_message_get_body (msg),
              NULL);

  chan_q = qstr (lc_channel_get_id (channel));
  room_q = qstr (lc_inbound_message_get_room_id (msg));
  plist  = inbound_to_expr (msg);
  expr   = g_strdup_printf ("(cmacs-libreclaw--on-message %s %s %s)",
                            chan_q, room_q, plist);

  cmacs_libreclaw_dispatch_expr (expr);
}

static void
on_connection_changed_cb (LcChannel *channel,
                          gboolean   connected,
                          gpointer   user_data)
{
  g_autofree gchar *chan_q = NULL;
  g_autofree gchar *expr   = NULL;
  (void)user_data;

  tell_rules (-1, connected ? "on_cm_lc_channel_connected"
                            : "on_cm_lc_channel_disconnected",
              "channel", lc_channel_get_id (channel), NULL);

  chan_q = qstr (lc_channel_get_id (channel));
  expr = g_strdup_printf ("(cmacs-libreclaw--on-channel-state %s %s)",
                          chan_q, connected ? "t" : "nil");
  cmacs_libreclaw_dispatch_expr (expr);
}

static void
on_channel_error_cb (LcChannel *channel, const GError *error,
                     gpointer user_data)
{
  (void)user_data;
  tell_rules (-1, "on_cm_lc_channel_error",
              "channel", lc_channel_get_id (channel),
              "error",   error != NULL ? error->message : NULL, NULL);
}

/* Whether MSG on CHANNEL is a rule's own, which rules are not told of. */
static gboolean
sent_by_rule (LcChannel *channel, LcOutboundMessage *msg)
{
#ifdef HAVE_CMACS_PODOMATION
  return pod_cmacs_libreclaw_module_sent_by_rule (
      lc_channel_get_id (channel), lc_outbound_message_get_target_room (msg),
      lc_outbound_message_get_body (msg));
#else
  (void) channel;
  (void) msg;
  return FALSE;
#endif
}

static void
on_message_sent_cb (LcChannel *channel, LcOutboundMessage *msg,
                    gpointer user_data)
{
  (void)user_data;
  if (sent_by_rule (channel, msg))
    return;
  tell_rules (-1, "on_cm_lc_response",
              "channel", lc_channel_get_id (channel),
              "room",    lc_outbound_message_get_target_room (msg),
              "body",    lc_outbound_message_get_body (msg), NULL);
}

static void
on_message_failed_cb (LcChannel *channel, LcOutboundMessage *msg,
                      const GError *error, gpointer user_data)
{
  (void)user_data;
  if (sent_by_rule (channel, msg))
    return;
  tell_rules (-1, "on_cm_lc_response_failed",
              "channel", lc_channel_get_id (channel),
              "room",    lc_outbound_message_get_target_room (msg),
              "body",    lc_outbound_message_get_body (msg),
              "error",   error != NULL ? error->message : NULL, NULL);
}

static void
on_session_created_cb (LcSessionManager *mgr, const gchar *key,
                       LcSession *session, gpointer user_data)
{
  (void)mgr;
  (void)session;
  (void)user_data;
  tell_rules (-1, "on_cm_lc_session_created", "session", key, NULL);
}

static void
on_session_removed_cb (LcSessionManager *mgr, const gchar *key,
                       gpointer user_data)
{
  (void)mgr;
  (void)user_data;
  tell_rules (-1, "on_cm_lc_session_destroyed", "session", key, NULL);
}

static void
on_channel_registered_cb (LcChannelManager *mgr,
                          LcChannel        *channel,
                          gpointer          user_data)
{
  GArray *ids;
  gulong h;

  (void)mgr;
  (void)user_data;

  if (g_per_channel_signals == NULL)
    g_per_channel_signals = g_hash_table_new_full (
        g_direct_hash, g_direct_equal, NULL,
        (GDestroyNotify) g_array_unref);

  ids = g_array_new (FALSE, FALSE, sizeof (gulong));
  h = g_signal_connect (channel, "connection-changed",
                        G_CALLBACK (on_connection_changed_cb), NULL);
  g_array_append_val (ids, h);
  h = g_signal_connect (channel, "error",
                        G_CALLBACK (on_channel_error_cb), NULL);
  g_array_append_val (ids, h);
  h = g_signal_connect (channel, "message-sent",
                        G_CALLBACK (on_message_sent_cb), NULL);
  g_array_append_val (ids, h);
  h = g_signal_connect (channel, "message-failed",
                        G_CALLBACK (on_message_failed_cb), NULL);
  g_array_append_val (ids, h);
  g_hash_table_insert (g_per_channel_signals, channel, ids);
}

/* ── Public wire/unwire ────────────────────────────────────────────── */

void
cmacs_libreclaw_room_wire_signals (LcApp *app)
{
  LcChannelManager *mgr;
  LcSessionManager *sessions;
  GList *channels;
  GList *l;

  if (app == NULL)
    return;

  mgr = lc_app_get_channel_manager (app);
  if (mgr == NULL)
    return;

  g_room_signals.message_received =
    g_signal_connect (mgr, "message-received",
                      G_CALLBACK (on_message_received_cb), NULL);
  g_room_signals.channel_registered =
    g_signal_connect (mgr, "channel-registered",
                      G_CALLBACK (on_channel_registered_cb), NULL);

  sessions = lc_app_get_session_manager (app);
  if (sessions != NULL)
    {
      g_room_signals.session_created =
        g_signal_connect (sessions, "session-created",
                          G_CALLBACK (on_session_created_cb), NULL);
      g_room_signals.session_removed =
        g_signal_connect (sessions, "session-removed",
                          G_CALLBACK (on_session_removed_cb), NULL);
    }

  /* Also wire any channels that were registered before we got here. */
  channels = lc_channel_manager_list_channels (mgr);
  for (l = channels; l != NULL; l = l->next)
    on_channel_registered_cb (mgr, l->data, NULL);
  g_list_free (channels);
}

void
cmacs_libreclaw_room_unwire_signals (LcApp *app)
{
  LcChannelManager *mgr;
  LcSessionManager *sessions;

  if (app == NULL)
    return;

#ifdef HAVE_CMACS_PODOMATION
  pod_cmacs_libreclaw_module_forget_sends ();
#endif

  /* The next app starts from its configuration. */
  g_clear_pointer (&joined_rooms, g_hash_table_unref);

  sessions = lc_app_get_session_manager (app);
  if (sessions != NULL)
    {
      g_clear_signal_handler (&g_room_signals.session_created, sessions);
      g_clear_signal_handler (&g_room_signals.session_removed, sessions);
    }

  mgr = lc_app_get_channel_manager (app);
  if (mgr != NULL)
    {
      if (g_room_signals.message_received != 0)
        {
          g_signal_handler_disconnect (mgr, g_room_signals.message_received);
          g_room_signals.message_received = 0;
        }
      if (g_room_signals.channel_registered != 0)
        {
          g_signal_handler_disconnect (mgr, g_room_signals.channel_registered);
          g_room_signals.channel_registered = 0;
        }
    }

  /* Drop per-channel handlers — the hash-table free func will release
   * the arrays, but we must disconnect handlers first since the
   * channels outlive the hash table.  */
  if (g_per_channel_signals != NULL)
    {
      GHashTableIter it;
      gpointer key, value;

      g_hash_table_iter_init (&it, g_per_channel_signals);
      while (g_hash_table_iter_next (&it, &key, &value))
        {
          LcChannel *ch = key;
          GArray    *ids = value;
          guint      i;

          for (i = 0; i < ids->len; i++)
            g_signal_handler_disconnect (ch, g_array_index (ids, gulong, i));
        }
      g_clear_pointer (&g_per_channel_signals, g_hash_table_unref);
    }
}

/* ── Joining and leaving a Matrix room ────────────────────────────── */

/* libreclaw's Matrix channel follows the rooms its user is in and has no
 * call for changing which those are, so the request is made here, as the
 * same user on the same homeserver.  It is asynchronous: this is Emacs's
 * main thread, and under --gowl the desktop's. */

/* Seconds a homeserver may say nothing.  A join over federation is slow. */
#define MEMBERSHIP_TIMEOUT 120

/* `joined_rooms' is for rooms that `channels.matrix.rooms' does not name:
 * with such a list the channel hears only what is on it. */

typedef struct
{
  gchar    *channel_id;
  gchar    *room;
  gboolean  join;
  GWeakRef  channel;
} Membership;

static void
membership_free (Membership *m)
{
  g_weak_ref_clear (&m->channel);
  g_free (m->channel_id);
  g_free (m->room);
  g_free (m);
}

G_DEFINE_AUTOPTR_CLEANUP_FUNC (Membership, membership_free)

/* The access token of `channels.matrix', from where libreclaw takes it:
 * the file if one is named, read again because it may have been rotated. */
static gchar *
matrix_access_token (LcConfig *config, GError **error)
{
  const gchar *file, *token = NULL;
  g_autofree gchar *path = NULL;
  g_autofree gchar *text = NULL;

  file = lc_config_get_channel_string (config, "matrix",
                                       "access_token_file");
  if (file == NULL)
    {
      token = lc_config_get_channel_string (config, "matrix",
                                            "access_token");
      if (token != NULL && *token != '\0')
        return g_strdup (token);
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_PERMISSION_DENIED,
                   "channels.matrix has no access token");
      return NULL;
    }

  path = lc_matrix_backend_expand_home (file);
  if (g_str_has_suffix (path, ".yaml") || g_str_has_suffix (path, ".yml"))
    {
      g_autoptr (YamlParser) parser = yaml_parser_new ();
      YamlNode *root;

      if (!yaml_parser_load_from_file (parser, path, error))
        return NULL;
      root = yaml_parser_get_root (parser);
      if (root != NULL && yaml_node_get_node_type (root) == YAML_NODE_MAPPING)
        token = yaml_mapping_get_string_member (yaml_node_get_mapping (root),
                                                "access_token");
      text = g_strdup (token);
    }
  else
    {
      g_autoptr (JsonParser) parser = json_parser_new ();
      JsonNode *root;

      if (!json_parser_load_from_file (parser, path, error))
        return NULL;
      root = json_parser_get_root (parser);
      if (root != NULL && JSON_NODE_HOLDS_OBJECT (root))
        {
          JsonObject *object = json_node_get_object (root);

          token = json_object_get_string_member_with_default
            (object, "access_token",
             json_object_get_string_member_with_default
             (object, "accessToken", NULL));
        }
      text = g_strdup (token);
    }

  if (text == NULL || *text == '\0')
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_PERMISSION_DENIED,
                   "No access token in %s", path);
      return NULL;
    }
  return g_steal_pointer (&text);
}

/* Let CHANNEL hear the rooms its configuration names and those joined
 * here.  An empty list there means every joined room, and stays one. */
static void
update_room_filter (LcMatrixChannel *channel)
{
  LcApp *app = cmacs_libreclaw_get_app ();
  g_auto (GStrv) configured = NULL;
  g_autoptr (GPtrArray) rooms = NULL;
  GHashTableIter iter;
  gpointer room;
  guint i;

  if (app == NULL)
    return;
  configured = lc_matrix_backend_config_room_ids (lc_app_get_config (app));
  if (configured == NULL || configured[0] == NULL)
    return;

  rooms = g_ptr_array_new ();
  for (i = 0; configured[i] != NULL; i++)
    g_ptr_array_add (rooms, configured[i]);
  if (joined_rooms != NULL)
    {
      g_hash_table_iter_init (&iter, joined_rooms);
      while (g_hash_table_iter_next (&iter, &room, NULL))
        if (!g_strv_contains ((const gchar *const *) configured, room))
          g_ptr_array_add (rooms, room);
    }
  g_ptr_array_add (rooms, NULL);
  lc_matrix_channel_set_rooms (channel,
                               (const gchar *const *) rooms->pdata);
}

/* What a homeserver answered, as an error to show, or NULL if it did as
 * asked.  A join names the room it ended in, which goes to ROOM_ID: what
 * was asked for may have been an alias. */
static gchar *
membership_answer (SoupMessage *msg, GBytes *body, gchar **room_id)
{
  g_autoptr (JsonParser) parser = json_parser_new ();
  JsonObject *object = NULL;
  const gchar *data, *said = NULL;
  gsize size = 0;
  guint status = soup_message_get_status (msg);

  data = body != NULL ? g_bytes_get_data (body, &size) : NULL;
  if (size > 0 && json_parser_load_from_data (parser, data, (gssize) size,
                                              NULL))
    {
      JsonNode *root = json_parser_get_root (parser);

      if (root != NULL && JSON_NODE_HOLDS_OBJECT (root))
        object = json_node_get_object (root);
    }

  if (SOUP_STATUS_IS_SUCCESSFUL (status))
    {
      if (object != NULL)
        *room_id = g_strdup (json_object_get_string_member_with_default
                             (object, "room_id", NULL));
      return NULL;
    }

  if (object != NULL)
    {
      said = json_object_get_string_member_with_default (object, "error",
                                                         NULL);
      if (said == NULL)
        said = json_object_get_string_member_with_default (object, "errcode",
                                                           NULL);
    }
  return said != NULL
    ? g_strdup_printf ("%s (HTTP %u)", said, status)
    : g_strdup_printf ("the homeserver answered HTTP %u", status);
}

static void
on_membership_done (GObject *source, GAsyncResult *res, gpointer data)
{
  g_autoptr (Membership) m = data;
  g_autoptr (GError) error = NULL;
  g_autoptr (GBytes) body = NULL;
  g_autoptr (LcMatrixChannel) channel = g_weak_ref_get (&m->channel);
  g_autofree gchar *room_id = NULL;
  g_autofree gchar *failure = NULL;
  g_autofree gchar *expr = NULL;
  g_autofree gchar *q_channel = NULL, *q_room = NULL, *q_failure = NULL;
  SoupMessage *msg;

  body = soup_session_send_and_read_finish (SOUP_SESSION (source), res,
                                            &error);
  msg = soup_session_get_async_result_message (SOUP_SESSION (source), res);
  failure = error != NULL ? g_strdup (error->message)
                          : membership_answer (msg, body, &room_id);

  /* Stopped meanwhile: the room was joined or left all the same, but
     there is no channel for it to matter to. */
  if (channel == NULL || cmacs_libreclaw_get_app () == NULL)
    return;

  if (room_id == NULL || !lc_matrix_backend_room_id_is_valid (room_id))
    {
      g_free (room_id);
      room_id = g_strdup (m->room);
    }

  if (failure == NULL)
    {
      if (joined_rooms == NULL)
        joined_rooms = g_hash_table_new_full (g_str_hash, g_str_equal,
                                              g_free, NULL);
      if (m->join)
        g_hash_table_add (joined_rooms, g_strdup (room_id));
      else
        g_hash_table_remove (joined_rooms, room_id);
      update_room_filter (channel);
    }
  else
    g_warning ("cmacs_libreclaw: could not %s %s: %s",
               m->join ? "join" : "leave", m->room, failure);

  q_channel = qstr (m->channel_id);
  q_room = qstr (room_id);
  q_failure = qstr (failure);
  expr = g_strdup_printf ("(cmacs-libreclaw--on-membership %s %s %s %s)",
                          q_channel, q_room, m->join ? "t" : "nil",
                          q_failure);
  cmacs_libreclaw_dispatch_expr (expr);
}

gboolean
cmacs_libreclaw_room_set_membership (LcChannel *channel, const gchar *room,
                                     gboolean join, GError **error)
{
  LcApp *app = cmacs_libreclaw_get_app ();
  g_autoptr (SoupSession) session = NULL;
  g_autoptr (SoupMessage) msg = NULL;
  g_autofree gchar *base = NULL, *escaped = NULL, *url = NULL;
  g_autofree gchar *token = NULL, *bearer = NULL;
  g_autoptr (GBytes) body = NULL;
  const gchar *homeserver;
  Membership *m;
  gsize len;

  if (app == NULL || !LC_IS_MATRIX_CHANNEL (channel))
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED,
                   "Only a Matrix channel has rooms to join or leave");
      return FALSE;
    }
  /* An alias (#name:server) can be joined but not left. */
  if (!lc_matrix_backend_room_id_is_valid (room)
      && !(join && room != NULL && room[0] == '#'
           && strchr (room, ':') != NULL && strlen (room) <= 255
           && g_utf8_validate (room, -1, NULL)))
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_INVALID_ARGUMENT,
                   join ? "Not a Matrix room id or alias: %s"
                        : "Not a Matrix room id: %s",
                   room != NULL ? room : "");
      return FALSE;
    }

  homeserver = lc_matrix_channel_get_homeserver (LC_MATRIX_CHANNEL (channel));
  if (homeserver == NULL)
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_INVALID_ARGUMENT,
                   "The channel has no homeserver");
      return FALSE;
    }
  token = matrix_access_token (lc_app_get_config (app), error);
  if (token == NULL)
    return FALSE;

  base = g_strdup (homeserver);
  for (len = strlen (base); len > 0 && base[len - 1] == '/'; len--)
    base[len - 1] = '\0';
  escaped = g_uri_escape_string (room, NULL, FALSE);
  url = join
    ? g_strdup_printf ("%s/_matrix/client/v3/join/%s", base, escaped)
    : g_strdup_printf ("%s/_matrix/client/v3/rooms/%s/leave", base, escaped);
  msg = soup_message_new (SOUP_METHOD_POST, url);
  if (msg == NULL)
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_INVALID_ARGUMENT,
                   "Not a homeserver address: %s", homeserver);
      return FALSE;
    }

  /* The token is for this server and no other it may point to. */
  soup_message_add_flags (msg, SOUP_MESSAGE_NO_REDIRECT);
  bearer = g_strdup_printf ("Bearer %s", token);
  soup_message_headers_replace (soup_message_get_request_headers (msg),
                                "Authorization", bearer);
  body = g_bytes_new_static ("{}", 2);
  soup_message_set_request_body_from_bytes (msg, "application/json", body);

  m = g_new0 (Membership, 1);
  m->channel_id = g_strdup (lc_channel_get_id (channel));
  m->room = g_strdup (room);
  m->join = join;
  g_weak_ref_init (&m->channel, channel);

  /* The request keeps the session until it is over. */
  session = soup_session_new_with_options ("timeout", MEMBERSHIP_TIMEOUT,
                                           NULL);
  soup_session_send_and_read_async (session, msg, G_PRIORITY_DEFAULT, NULL,
                                    on_membership_done, m);
  return TRUE;
}

void
syms_of_cmacs_libreclaw_room (void)
{
  /* No user-visible DEFUNs here — the room bridge is purely C-side
   * plumbing that feeds dispatch symbols defined in cmacs-libreclaw.c. */
}

#endif /* HAVE_CMACS_LIBRECLAW */
