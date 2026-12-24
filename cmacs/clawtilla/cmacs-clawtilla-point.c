/* cmacs-clawtilla-point.c -- Point and Chat: asking an agent about the screen

Copyright (C) 2026 Zach Podbielniak

This file is part of GNU Emacs.

SPDX-License-Identifier: AGPL-3.0-or-later  */

#include <config.h>

#ifdef HAVE_CMACS_CLAWTILLA

/* Sees <clawtilla.h>, never lisp.h.  See cmacs-clawtilla.h.  */
#include <clawtilla.h>
#include <glib.h>
#include <json-glib/json-glib.h>

#include "cmacs-clawtilla.h"
#include "cmacs-clawtilla-ask.h"

/* What was captured, and the conversations about it, by id.  Ids only go
   up, so one that was closed finds nothing.  */
static GHashTable *captures;    /* uint64_t -> ClawtPointContext * */
static GHashTable *talks;       /* uint64_t -> Talk * */
static uint64_t    next_id = 1;

typedef struct
{
  uint64_t           id;
  uint64_t           handle;
  ClawtClient       *client;    /* borrowed: compared, never used */
  ClawtPointSession *session;
} Talk;

static void
talk_free (gpointer data)
{
  Talk *talk = data;

  g_signal_handlers_disconnect_by_data (talk->session, talk);
  g_object_unref (talk->session);
  g_free (talk);
}

static void
tables_init (void)
{
  if (captures != NULL)
    return;

  captures = g_hash_table_new_full (g_int64_hash, g_int64_equal, g_free,
                                    (GDestroyNotify) clawt_point_context_unref);
  talks = g_hash_table_new_full (g_int64_hash, g_int64_equal, g_free,
                                 talk_free);
}

static uint64_t *
new_key (uint64_t id)
{
  uint64_t *key = g_new (uint64_t, 1);

  *key = id;
  return key;
}

static Talk *
talk_of (uint64_t id)
{
  return talks != NULL ? g_hash_table_lookup (talks, &id) : NULL;
}

/* ------------------------------------------------------------------
   Capturing.
   ------------------------------------------------------------------ */

static void
on_captured (GObject *source, GAsyncResult *result, gpointer data)
{
  uint64_t *cookie = data;
  g_autoptr (GError) error = NULL;
  ClawtPointContext *context = clawt_point_capture_finish (result, &error);

  (void) source;

  if (context == NULL)
    cmacs_clawt_deliver_reply (*cookie, NULL,
                               error != NULL ? error->message
                                             : "nothing was captured");
  else
    {
      g_autoptr (JsonBuilder) builder = json_builder_new ();
      g_autofree gchar *detail = clawt_point_context_chip_detail (context);
      g_autofree char *json = NULL;
      GPtrArray *notes = clawt_point_context_get_notes (context);
      uint64_t id = next_id++;
      guint i;

      json_builder_begin_object (builder);
      ask_put_int (builder, "id", (gint64) id);
      ask_put (builder, "app", clawt_point_context_get_app_id (context));
      ask_put (builder, "title",
               clawt_point_context_get_window_title (context));
      ask_put (builder, "detail", detail);
      ask_put_bool (builder, "image",
                    clawt_point_context_get_image (context) != NULL);
      json_builder_set_member_name (builder, "notes");
      json_builder_begin_array (builder);

      for (i = 0; notes != NULL && i < notes->len; i++)
        json_builder_add_string_value (builder, g_ptr_array_index (notes, i));

      json_builder_end_array (builder);
      json_builder_end_object (builder);
      json = ask_finish (builder);

      tables_init ();
      g_hash_table_insert (captures, new_key (id), context);
      cmacs_clawt_deliver_reply (*cookie, json, NULL);
    }

  g_free (cookie);
}

void
cmacs_clawt_point_capture (bool identify_only, uint64_t cookie)
{
  g_autoptr (GError) error = NULL;
  g_autoptr (ClawtPointSettings) settings
    = clawt_point_settings_load (NULL, &error);

  /* The deny list is in that file.  One that cannot be read may hold a
     rule about the very window under the pointer, so nothing is.  */
  if (settings == NULL)
    {
      cmacs_clawt_deliver_reply (cookie, NULL,
                                 error != NULL ? error->message
                                               : "point.yaml was not read");
      return;
    }

  if (identify_only)
    clawt_point_settings_set_identify_only (settings, TRUE);

  clawt_point_capture_async (settings, NULL, on_captured, new_key (cookie));
}

bool
cmacs_clawt_point_drop (uint64_t capture)
{
  return captures != NULL && g_hash_table_remove (captures, &capture);
}

/* The picture's bytes, the capture's own.  */
void
cmacs_clawt_point_image (uint64_t capture, const void **data, size_t *size)
{
  ClawtPointContext *context = captures != NULL
    ? g_hash_table_lookup (captures, &capture) : NULL;
  GBytes *png = context != NULL ? clawt_point_context_get_image (context)
                                : NULL;
  gsize length = 0;

  *data = png != NULL ? g_bytes_get_data (png, &length) : NULL;
  *size = length;
}

/* ------------------------------------------------------------------
   The conversation.
   ------------------------------------------------------------------ */

static void
on_talk_changed (ClawtPointSession *session, gpointer data)
{
  Talk *talk = data;
  g_autofree char *json
    = g_strdup_printf ("{\"id\":%" G_GUINT64_FORMAT "}", talk->id);

  (void) session;
  cmacs_clawt_deliver_event (talk->handle, "client.point", json);
}

uint64_t
cmacs_clawt_point_open (uint64_t handle, uint64_t capture,
                        const char *agents_json, const char *chief,
                        const char *agent)
{
  ClawtClient *client = cmacs_clawt_borrow_client (handle);
  ClawtPointContext *context = captures != NULL
    ? g_hash_table_lookup (captures, &capture) : NULL;
  g_autoptr (ClawtPointSettings) settings = NULL;
  g_autoptr (JsonParser) parser = json_parser_new ();
  JsonNode *root = NULL;
  Talk *talk;

  if (client == NULL || context == NULL)
    return 0;

  settings = clawt_point_settings_load (NULL, NULL);

  if (settings == NULL)
    return 0;

  if (agents_json != NULL
      && json_parser_load_from_data (parser, agents_json, -1, NULL))
    root = json_parser_get_root (parser);

  talk = g_new0 (Talk, 1);
  talk->id = next_id++;
  talk->handle = handle;
  talk->client = client;
  talk->session = clawt_point_session_new (client, settings);
  clawt_point_session_set_context (talk->session, context);
  clawt_point_session_set_agents (talk->session,
                                  root != NULL && JSON_NODE_HOLDS_ARRAY (root)
                                  ? json_node_get_array (root) : NULL, chief);

  if (agent != NULL)
    clawt_point_session_set_agent (talk->session, agent);

  /* Last, so what was just set is not reported as a change.  */
  g_signal_connect (talk->session, "changed", G_CALLBACK (on_talk_changed),
                    talk);
  g_hash_table_insert (talks, new_key (talk->id), talk);
  return talk->id;
}

bool
cmacs_clawt_point_set_agent (uint64_t id, const char *agent)
{
  Talk *talk = talk_of (id);

  if (talk == NULL)
    return false;

  clawt_point_session_set_agent (talk->session, agent);
  return true;
}

char *
cmacs_clawt_point_state (uint64_t id)
{
  Talk *talk = talk_of (id);
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  ClawtPointSessionState state;
  guint i;

  if (talk == NULL)
    return NULL;

  state = clawt_point_session_get_state (talk->session);
  json_builder_begin_object (builder);
  ask_put (builder, "agent", clawt_point_session_get_agent (talk->session));
  ask_put (builder, "name",
           clawt_point_session_get_agent_name (talk->session));
  ask_put (builder, "room", clawt_point_session_get_room (talk->session));
  ask_put (builder, "state",
           state == CLAWT_POINT_SESSION_SENDING ? "sending"
           : state == CLAWT_POINT_SESSION_WAITING ? "waiting"
           : state == CLAWT_POINT_SESSION_FAILED ? "failed" : "composing");
  ask_put (builder, "status", clawt_point_session_get_status (talk->session));
  json_builder_set_member_name (builder, "turns");
  json_builder_begin_array (builder);

  for (i = 0; i < clawt_point_session_get_turn_count (talk->session); i++)
    {
      gboolean mine = FALSE;
      const gchar *text = clawt_point_session_get_turn (talk->session, i,
                                                        &mine);

      json_builder_begin_object (builder);
      ask_put_bool (builder, "mine", mine);
      ask_put (builder, "text", text);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  json_builder_end_object (builder);
  return ask_finish (builder);
}

static void
on_sent (GObject *source, GAsyncResult *result, gpointer data)
{
  uint64_t *cookie = data;
  g_autoptr (GError) error = NULL;
  gboolean sent
    = clawt_point_session_send_finish (CLAWT_POINT_SESSION (source), result,
                                       &error);

  cmacs_clawt_deliver_reply (*cookie, sent ? "{}" : NULL,
                             sent ? NULL
                             : error != NULL ? error->message
                             : "the message was not sent");
  g_free (cookie);
}

bool
cmacs_clawt_point_send (uint64_t id, bool work, const char *text,
                        uint64_t cookie)
{
  Talk *talk = talk_of (id);

  if (talk == NULL)
    return false;

  clawt_point_session_send_async (talk->session,
                                  work ? CLAWT_POINT_MODE_WORK
                                       : CLAWT_POINT_MODE_ASK,
                                  text, NULL, on_sent, new_key (cookie));
  return true;
}

bool
cmacs_clawt_point_close (uint64_t id)
{
  return talks != NULL && g_hash_table_remove (talks, &id);
}

/* An event of CLIENT's stream: the answer, or the step the agent is on.
   The conversations are listed first, because taking one runs Lisp, and
   Lisp may close another.  */
void
cmacs_clawt_point_take_event (ClawtClient *client, ClawtEvent *event)
{
  g_autoptr (GPtrArray) sessions = NULL;
  GHashTableIter iter;
  gpointer value;
  guint i;

  if (talks == NULL || g_hash_table_size (talks) == 0)
    return;

  sessions = g_ptr_array_new_with_free_func (g_object_unref);
  g_hash_table_iter_init (&iter, talks);

  while (g_hash_table_iter_next (&iter, NULL, &value))
    if (((Talk *) value)->client == client)
      g_ptr_array_add (sessions, g_object_ref (((Talk *) value)->session));

  for (i = 0; i < sessions->len; i++)
    clawt_point_session_handle_event (g_ptr_array_index (sessions, i), event);
}

void
cmacs_clawt_point_forget (ClawtClient *client)
{
  GHashTableIter iter;
  gpointer value;

  if (talks == NULL)
    return;

  g_hash_table_iter_init (&iter, talks);

  while (g_hash_table_iter_next (&iter, NULL, &value))
    if (((Talk *) value)->client == client)
      g_hash_table_iter_remove (&iter);
}

/* ------------------------------------------------------------------
   The settings.
   ------------------------------------------------------------------ */

static void
on_set (GObject *source, GAsyncResult *result, gpointer data)
{
  uint64_t *cookie = data;
  g_autoptr (GError) error = NULL;
  gboolean saved = clawt_point_settings_set_key_finish (result, &error);

  (void) source;
  cmacs_clawt_deliver_reply (*cookie, saved ? "{}" : NULL,
                             saved ? NULL
                             : error != NULL ? error->message
                             : "point.yaml was not written");
  g_free (cookie);
}

void
cmacs_clawt_point_set (const char *path, const char *key, const char *text,
                       uint64_t cookie)
{
  clawt_point_settings_set_key_async (path, key, text, NULL, on_set,
                                      new_key (cookie));
}

#endif /* HAVE_CMACS_CLAWTILLA */
