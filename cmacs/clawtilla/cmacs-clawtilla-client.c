/* Clawtilla fleet client for CMacs -- transport.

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

#ifdef HAVE_CMACS_CLAWTILLA

/* This translation unit must not see lisp.h.  See cmacs-clawtilla.h.  */
#include <clawtilla.h>
#include <glib.h>
#include <json-glib/json-glib.h>
#include <string.h>

#include "cmacs-clawtilla.h"

/* ------------------------------------------------------------------
   Connections, by handle.

   The table owns a ref on each ClawtClient.  A handle is never reused:
   `next_handle' only increases, so a reply that arrives for a
   connection Lisp already closed finds nothing rather than finding
   whatever took its place.
   ------------------------------------------------------------------ */

typedef struct
{
  uint64_t      handle;
  ClawtClient  *client;

  /* Getting a lost link back.  The library can do that itself, but its
     retry connects, says hello and subscribes with the blocking calls,
     from a timer on the editor's own loop: a daemon behind a route that
     went away froze Emacs -- the desktop, under `--gowl' -- for minutes
     at a time.  So the library's stays off and this one uses the async
     connect.  */
  gboolean      auto_reconnect;
  guint         retry_delay;    /* seconds until the next try */
  GSource      *retry;          /* the wait for it, or NULL */
  GCancellable *attempt;        /* a connect that is out, or NULL */
  GSource      *attempt_limit;  /* gives up on a retry, or NULL */
} CmacsClawtConn;

/* What the library's own retry waits, doubling, in seconds.  */
#define CMACS_CLAWT_RETRY_FIRST 1
#define CMACS_CLAWT_RETRY_MOST  60
/* How long one retry may take.  A lost SYN is otherwise given up by the
   kernel after two minutes, long after the route may be back.  */
#define CMACS_CLAWT_RETRY_LIMIT 30

static GHashTable *cmacs_clawt_conns;   /* uint64_t -> CmacsClawtConn * */
static uint64_t    cmacs_clawt_next_handle = 1;

/* A request in flight: which Lisp callback is owed the answer.  */
typedef struct
{
  uint64_t handle;
  uint64_t cookie;
} CmacsClawtCall;

static void
cmacs_clawt_clear_source (GSource **source)
{
  if (*source != NULL)
    {
      g_source_destroy (*source);
      g_clear_pointer (source, g_source_unref);
    }
}

/* Stop trying to connect: the wait, and a connect that is out.  */
static void
cmacs_clawt_stop_trying (CmacsClawtConn *conn)
{
  cmacs_clawt_clear_source (&conn->retry);
  cmacs_clawt_clear_source (&conn->attempt_limit);

  if (conn->attempt != NULL)
    {
      GCancellable *attempt = g_steal_pointer (&conn->attempt);

      g_cancellable_cancel (attempt);
      g_object_unref (attempt);
    }
}

static void
cmacs_clawt_conn_free (gpointer data)
{
  CmacsClawtConn *conn = data;

  conn->auto_reconnect = FALSE;
  cmacs_clawt_stop_trying (conn);

  if (conn->client != NULL)
    {
      /* Handlers first: disconnecting emits `disconnected', and a
         delivery into Lisp from inside teardown would run against a
         handle the table is in the middle of removing.  */
      g_signal_handlers_disconnect_by_data (conn->client, conn);
      /* What was hung on the client holds a reference to it, so it goes
         by name here or neither is ever freed.  */
      cmacs_clawt_remote_forget (conn->client);
      cmacs_clawt_point_forget (conn->client);
      cmacs_clawt_call_lost (conn->client, true);
      clawt_client_set_auto_reconnect (conn->client, FALSE);
      clawt_client_disconnect (conn->client);
      g_clear_object (&conn->client);
    }

  g_free (conn);
}

void
cmacs_clawt_init (void)
{
  if (cmacs_clawt_conns != NULL)
    return;

  cmacs_clawt_conns = g_hash_table_new_full (g_int64_hash, g_int64_equal,
                                             g_free, cmacs_clawt_conn_free);
}

static CmacsClawtConn *
cmacs_clawt_lookup (uint64_t handle)
{
  if (cmacs_clawt_conns == NULL)
    return NULL;

  return g_hash_table_lookup (cmacs_clawt_conns, &handle);
}

static ClawtClient *
cmacs_clawt_client (uint64_t handle)
{
  CmacsClawtConn *conn = cmacs_clawt_lookup (handle);

  return conn != NULL ? conn->client : NULL;
}

/* For the drawn office, which is in a file of its own.  Borrowed. */
ClawtClient *
cmacs_clawt_borrow_client (uint64_t handle)
{
  return cmacs_clawt_client (handle);
}

/* ------------------------------------------------------------------
   Marshalling.

   Only strings cross into the DEFUN half, so a JsonNode is serialised
   here and parsed by `json-parse-string' there.  That keeps json-glib
   entirely on this side and means a malformed reply is a Lisp error at
   a point Lisp can catch, rather than a CRITICAL in a GLib callback
   where signalling would abort Emacs instead of unwinding.
   ------------------------------------------------------------------ */

static char *
cmacs_clawt_node_to_json (JsonNode *node)
{
  g_autoptr (JsonGenerator) generator = NULL;

  if (node == NULL)
    return g_strdup ("{}");

  generator = json_generator_new ();
  json_generator_set_root (generator, node);

  return json_generator_to_data (generator, NULL);
}

static JsonNode *
cmacs_clawt_json_to_node (const char *json)
{
  g_autoptr (JsonParser) parser = NULL;
  g_autoptr (GError) error = NULL;
  JsonNode *root;

  if (json == NULL || *json == '\0')
    return NULL;

  parser = json_parser_new ();

  if (!json_parser_load_from_data (parser, json, -1, &error))
    return NULL;

  /* A parser that read an empty document has a NULL root, and
     json_node_copy() of that is a CRITICAL rather than NULL back.  The
     empty payload is not exotic: it is what a caller sends for a frame
     that takes none.  */
  root = json_parser_get_root (parser);

  return root != NULL ? json_node_copy (root) : NULL;
}

/* ------------------------------------------------------------------
   Events and connection state, pushed at Lisp.
   ------------------------------------------------------------------ */

/* The `event' signal carries a ClawtEvent, not a JsonNode.

   Getting that wrong is not a compile error -- a GObject signal
   marshals through a pointer either way -- so the struct arrived and
   was read as a node.  json-glib caught it (`JSON_NODE_IS_VALID'
   checks the ref count, which on a foreign struct is whatever happened
   to be at that offset) and every event logged two CRITICALs while the
   transcript went on looking correct, because the JSON handed to Lisp
   was built from the same wrong pointer and came out empty.

   `clawt_event_to_json' is the conversion, and it is the daemon's own:
   an event's shape is not something a client should be assembling from
   accessors.  */
static void
cmacs_clawt_on_event (ClawtClient *client, ClawtEvent *event, gpointer data)
{
  CmacsClawtConn *conn = data;
  g_autoptr (JsonNode) node = NULL;
  g_autofree char *json = NULL;
  const char *kind;

  (void) client;

  if (event == NULL)
    return;

  cmacs_clawt_point_take_event (client, event);

  node = clawt_event_to_json (event);
  json = cmacs_clawt_node_to_json (node);
  kind = clawt_event_get_kind (event);

  cmacs_clawt_deliver_event (conn->handle, kind != NULL ? kind : "", json);
}

typedef struct
{
  uint64_t      handle;
  GCancellable *attempt;        /* a ref, to know this attempt by */
} CmacsClawtRetry;

static void cmacs_clawt_retry_later (CmacsClawtConn *conn);

static void
cmacs_clawt_on_retry_done (GObject *source, GAsyncResult *result,
                           gpointer data)
{
  CmacsClawtRetry *retry = data;
  CmacsClawtConn *conn = cmacs_clawt_lookup (retry->handle);
  g_autoptr (GError) error = NULL;
  gboolean connected = clawt_client_connect_finish (CLAWT_CLIENT (source),
                                                    result, &error);

  /* Closed, or told to stop, meanwhile: then it is nobody's.  */
  if (conn != NULL && conn->attempt == retry->attempt)
    {
      cmacs_clawt_clear_source (&conn->attempt_limit);
      g_clear_object (&conn->attempt);

      if (!connected && conn->auto_reconnect)
        {
          conn->retry_delay = MIN (conn->retry_delay * 2,
                                   CMACS_CLAWT_RETRY_MOST);
          cmacs_clawt_retry_later (conn);
        }
    }

  g_object_unref (retry->attempt);
  g_free (retry);
}

static gboolean
cmacs_clawt_retry_too_long (gpointer data)
{
  CmacsClawtConn *conn = data;

  g_clear_pointer (&conn->attempt_limit, g_source_unref);

  /* The attempt still ends in `cmacs_clawt_on_retry_done', which is
     where the next one is arranged.  */
  if (conn->attempt != NULL)
    g_cancellable_cancel (conn->attempt);

  return G_SOURCE_REMOVE;
}

static gboolean
cmacs_clawt_retry_now (gpointer data)
{
  CmacsClawtConn *conn = data;
  CmacsClawtRetry *retry;

  g_clear_pointer (&conn->retry, g_source_unref);

  if (!conn->auto_reconnect || conn->attempt != NULL
      || clawt_client_is_connected (conn->client))
    return G_SOURCE_REMOVE;

  conn->attempt = g_cancellable_new ();
  conn->attempt_limit = g_timeout_source_new_seconds (CMACS_CLAWT_RETRY_LIMIT);
  g_source_set_callback (conn->attempt_limit, cmacs_clawt_retry_too_long,
                         conn, NULL);
  g_source_attach (conn->attempt_limit,
                   clawt_client_get_context (conn->client));

  retry = g_new0 (CmacsClawtRetry, 1);
  retry->handle = conn->handle;
  retry->attempt = g_object_ref (conn->attempt);

  /* This subscribes again too, from the last cursor, and says `resync'
     when the daemon cannot resume from it.  On the client's context: a
     source's callback has no thread default of its own.  */
  g_main_context_push_thread_default (clawt_client_get_context (conn->client));
  clawt_client_connect_async (conn->client, conn->attempt,
                              cmacs_clawt_on_retry_done, retry);
  g_main_context_pop_thread_default (clawt_client_get_context (conn->client));

  return G_SOURCE_REMOVE;
}

static void
cmacs_clawt_retry_later (CmacsClawtConn *conn)
{
  if (conn->retry != NULL)
    return;

  conn->retry = g_timeout_source_new_seconds (conn->retry_delay);
  g_source_set_callback (conn->retry, cmacs_clawt_retry_now, conn, NULL);
  g_source_attach (conn->retry, clawt_client_get_context (conn->client));
}

static void
cmacs_clawt_on_connected (ClawtClient *client, gpointer data)
{
  CmacsClawtConn *conn = data;

  (void) client;
  conn->retry_delay = CMACS_CLAWT_RETRY_FIRST;

  /* The attempt is over here, not where its callback runs: the link may
     be lost again in between, and that has to arrange a retry.  */
  cmacs_clawt_clear_source (&conn->attempt_limit);
  g_clear_object (&conn->attempt);

  cmacs_clawt_deliver_state (conn->handle, "connected");
}

static void
cmacs_clawt_on_disconnected (ClawtClient *client, gpointer data)
{
  CmacsClawtConn *conn = data;
  uint64_t handle = conn->handle;

  /* Before the news of it, so whoever draws the state finds it being
     retried.  An attempt that is out arranges the next one itself.  */
  if (conn->auto_reconnect && conn->attempt == NULL)
    cmacs_clawt_retry_later (conn);

  /* Each of these runs Lisp, which may close the connection.  */
  cmacs_clawt_call_lost (client, false);
  cmacs_clawt_deliver_state (handle, "disconnected");
}

static void
cmacs_clawt_on_resync (ClawtClient *client, gpointer data)
{
  CmacsClawtConn *conn = data;

  (void) client;

  /* A resync means the event stream has a gap in it: the cursor could
     not be resumed, so anything cached from before is suspect and the
     client has to refetch rather than append.  */
  cmacs_clawt_deliver_state (conn->handle, "resync");
}

/* ------------------------------------------------------------------
   Connecting.  Always async: the blocking form turns the caller's main
   context, and here that context is the editor's -- and under `--gowl'
   the compositor's.
   ------------------------------------------------------------------ */

static void
cmacs_clawt_on_connect_done (GObject *source, GAsyncResult *result,
                             gpointer data)
{
  CmacsClawtCall *call = data;
  CmacsClawtConn *conn = cmacs_clawt_lookup (call->handle);
  g_autoptr (GError) error = NULL;

  if (conn != NULL)
    g_clear_object (&conn->attempt);

  if (clawt_client_connect_finish (CLAWT_CLIENT (source), result, &error))
    cmacs_clawt_deliver_reply (call->cookie, "{}", NULL);
  else
    cmacs_clawt_deliver_reply (call->cookie, NULL,
                               error != NULL ? error->message
                                             : "the connection failed");

  g_free (call);
}

static uint64_t
cmacs_clawt_adopt (ClawtClient *client, uint64_t cookie)
{
  CmacsClawtConn *conn;
  CmacsClawtCall *call;
  uint64_t *key;

  cmacs_clawt_init ();

  conn = g_new0 (CmacsClawtConn, 1);
  conn->handle = cmacs_clawt_next_handle++;
  conn->client = client;
  conn->retry_delay = CMACS_CLAWT_RETRY_FIRST;
  /* See CmacsClawtConn: its retry blocks.  */
  clawt_client_set_auto_reconnect (client, FALSE);

  g_signal_connect (client, "event", G_CALLBACK (cmacs_clawt_on_event), conn);
  g_signal_connect (client, "connected",
                    G_CALLBACK (cmacs_clawt_on_connected), conn);
  g_signal_connect (client, "disconnected",
                    G_CALLBACK (cmacs_clawt_on_disconnected), conn);
  g_signal_connect (client, "resync", G_CALLBACK (cmacs_clawt_on_resync),
                    conn);

  key = g_new (uint64_t, 1);
  *key = conn->handle;
  g_hash_table_insert (cmacs_clawt_conns, key, conn);

  call = g_new0 (CmacsClawtCall, 1);
  call->handle = conn->handle;
  call->cookie = cookie;

  conn->attempt = g_cancellable_new ();
  clawt_client_connect_async (client, conn->attempt,
                              cmacs_clawt_on_connect_done, call);

  return conn->handle;
}

uint64_t
cmacs_clawt_connect_local (const char *socket_path, uint64_t cookie)
{
  g_autofree char *resolved = NULL;
  ClawtClient *client;

  if (socket_path == NULL || *socket_path == '\0')
    {
      resolved = clawt_client_default_socket_path ();
      socket_path = resolved;
    }

  client = clawt_client_new (socket_path);

  if (client == NULL)
    return 0;

  return cmacs_clawt_adopt (client, cookie);
}

uint64_t
cmacs_clawt_connect_tcp (const char *host, int port, const char *token,
                         bool tls, bool accept_unknown_certificate,
                         uint64_t cookie)
{
  ClawtClient *client;

  if (host == NULL || *host == '\0' || port <= 0 || port > 65535)
    return 0;

  client = clawt_client_new_tcp (host, (guint16) port, token);

  if (client == NULL)
    return 0;

  if (tls)
    clawt_client_set_tls (client, TRUE, accept_unknown_certificate);

  return cmacs_clawt_adopt (client, cookie);
}

/* ------------------------------------------------------------------
   Requests.
   ------------------------------------------------------------------ */

static void
cmacs_clawt_on_request_done (GObject *source, GAsyncResult *result,
                             gpointer data)
{
  CmacsClawtCall *call = data;
  g_autoptr (JsonNode) reply = NULL;
  g_autoptr (GError) error = NULL;
  g_autofree char *json = NULL;

  reply = clawt_client_request_finish (CLAWT_CLIENT (source), result, &error);

  if (reply == NULL)
    cmacs_clawt_deliver_reply (call->cookie, NULL,
                               error != NULL ? error->message
                                             : "the request failed");
  else
    {
      json = cmacs_clawt_node_to_json (reply);
      cmacs_clawt_deliver_reply (call->cookie, json, NULL);
    }

  g_free (call);
}

bool
cmacs_clawt_request (uint64_t handle, const char *kind,
                     const char *payload_json, unsigned int timeout,
                     uint64_t cookie)
{
  ClawtClient *client = cmacs_clawt_client (handle);
  CmacsClawtCall *call;
  JsonNode *payload;

  if (client == NULL || kind == NULL || *kind == '\0')
    return false;

  payload = cmacs_clawt_json_to_node (payload_json);

  call = g_new0 (CmacsClawtCall, 1);
  call->handle = handle;
  call->cookie = cookie;

  /* The request takes the payload; there is nothing to free here.  The
     library ends it once, with the reply or with the timeout, and drops
     a reply that arrives after that.  */
  clawt_client_request_async_full (client, kind, payload, timeout, NULL,
                                   cmacs_clawt_on_request_done, call);

  return true;
}

/* ------------------------------------------------------------------
   Files, in pieces when one frame does not hold them.

   The library cuts and joins them, and only so many travel at once; the
   bytes never pass through Lisp.  Reading a file is a worker's job: the
   main thread is the desktop under `--gowl'.
   ------------------------------------------------------------------ */

typedef struct
{
  uint64_t  cookie;
  char     *agent;
  char     *path;
  ClawtClient *client;          /* a ref */
} CmacsClawtFile;

static void
cmacs_clawt_file_free (CmacsClawtFile *file)
{
  g_free (file->agent);
  g_free (file->path);
  g_clear_object (&file->client);
  g_free (file);
}

/* Answer FILE's callback and free it.  */
static void
cmacs_clawt_file_done (CmacsClawtFile *file, const char *json,
                       const GError *error)
{
  cmacs_clawt_deliver_reply (file->cookie, json,
                             json != NULL ? NULL
                             : error != NULL ? error->message
                             : "the file did not travel");
  cmacs_clawt_file_free (file);
}

static void
cmacs_clawt_on_file_put (GObject *source, GAsyncResult *result, gpointer data)
{
  g_autoptr (GError) error = NULL;
  g_autoptr (JsonNode) reply
    = clawt_client_put_attachment_finish (CLAWT_CLIENT (source), result,
                                          &error);
  g_autofree char *json = reply != NULL ? cmacs_clawt_node_to_json (reply)
                                        : NULL;

  cmacs_clawt_file_done (data, json, error);
}

static void
cmacs_clawt_file_load (GTask *task, gpointer source, gpointer data,
                       GCancellable *cancellable)
{
  CmacsClawtFile *file = data;
  g_autoptr (GFile) path = g_file_new_for_path (file->path);
  GError *error = NULL;
  GBytes *bytes = clawt_attachment_load (path, &error);

  (void) source;
  (void) cancellable;

  if (bytes != NULL)
    g_task_return_pointer (task, bytes, (GDestroyNotify) g_bytes_unref);
  else
    g_task_return_error (task, error);
}

static void
cmacs_clawt_on_file_loaded (GObject *source, GAsyncResult *result,
                            gpointer data)
{
  CmacsClawtFile *file = data;
  g_autoptr (GError) error = NULL;
  g_autoptr (GBytes) bytes = g_task_propagate_pointer (G_TASK (result),
                                                       &error);
  g_autofree char *name = g_path_get_basename (file->path);

  (void) source;

  if (bytes == NULL)
    cmacs_clawt_file_done (file, NULL, error);
  else
    clawt_client_put_attachment_async (file->client, file->agent, name, bytes,
                                       NULL, cmacs_clawt_on_file_put, file);
}

bool
cmacs_clawt_file_put (uint64_t handle, const char *agent, const char *path,
                      uint64_t cookie)
{
  ClawtClient *client = cmacs_clawt_client (handle);
  CmacsClawtFile *file;
  g_autoptr (GTask) task = NULL;

  if (client == NULL)
    return false;

  file = g_new0 (CmacsClawtFile, 1);
  file->cookie = cookie;
  file->agent = g_strdup (agent);
  file->path = g_strdup (path);
  file->client = g_object_ref (client);

  /* The struct outlives the task: its callback carries it on.  */
  task = g_task_new (NULL, NULL, cmacs_clawt_on_file_loaded, file);
  g_task_set_task_data (task, file, NULL);
  g_task_run_in_thread (task, cmacs_clawt_file_load);
  return true;
}

static void
cmacs_clawt_on_file_saved (GObject *source, GAsyncResult *result,
                           gpointer data)
{
  g_autoptr (GError) error = NULL;
  gboolean saved = g_file_replace_contents_finish (G_FILE (source), result,
                                                   NULL, &error);

  cmacs_clawt_file_done (data, saved ? "{}" : NULL, error);
}

static void
cmacs_clawt_on_file_got (GObject *source, GAsyncResult *result, gpointer data)
{
  CmacsClawtFile *file = data;
  g_autoptr (GError) error = NULL;
  g_autoptr (GBytes) bytes
    = clawt_client_get_attachment_finish (CLAWT_CLIENT (source), result, NULL,
                                          &error);
  g_autoptr (GFile) path = NULL;

  if (bytes == NULL)
    {
      cmacs_clawt_file_done (file, NULL, error);
      return;
    }

  /* The person's alone: an attachment may be anything.  */
  path = g_file_new_for_path (file->path);
  g_file_replace_contents_bytes_async (path, bytes, NULL, FALSE,
                                       G_FILE_CREATE_PRIVATE
                                       | G_FILE_CREATE_REPLACE_DESTINATION,
                                       NULL, cmacs_clawt_on_file_saved, file);
}

bool
cmacs_clawt_file_get (uint64_t handle, const char *id, const char *path,
                      uint64_t cookie)
{
  ClawtClient *client = cmacs_clawt_client (handle);
  CmacsClawtFile *file;

  if (client == NULL)
    return false;

  file = g_new0 (CmacsClawtFile, 1);
  file->cookie = cookie;
  file->path = g_strdup (path);

  clawt_client_get_attachment_async (client, id, NULL,
                                     cmacs_clawt_on_file_got, file);
  return true;
}

static void
cmacs_clawt_on_subscribe_done (GObject *source, GAsyncResult *result,
                               gpointer data)
{
  CmacsClawtCall *call = data;
  g_autoptr (GError) error = NULL;
  gboolean resumed = FALSE;

  if (clawt_client_subscribe_finish (CLAWT_CLIENT (source), result, &resumed,
                                     &error))
    {
      g_autofree char *json =
        g_strdup_printf ("{\"resumed\":%s}", resumed ? "true" : "false");

      cmacs_clawt_deliver_reply (call->cookie, json, NULL);
    }
  else
    cmacs_clawt_deliver_reply (call->cookie, NULL,
                               error != NULL ? error->message
                                             : "the subscribe failed");

  g_free (call);
}

bool
cmacs_clawt_subscribe (uint64_t handle, uint64_t cursor, uint64_t cookie)
{
  ClawtClient *client = cmacs_clawt_client (handle);
  CmacsClawtCall *call;

  if (client == NULL)
    return false;

  call = g_new0 (CmacsClawtCall, 1);
  call->handle = handle;
  call->cookie = cookie;

  clawt_client_subscribe_async (client, cursor, NULL,
                                cmacs_clawt_on_subscribe_done, call);

  return true;
}

/* ------------------------------------------------------------------
   Connection state.
   ------------------------------------------------------------------ */

bool
cmacs_clawt_disconnect (uint64_t handle)
{
  CmacsClawtConn *conn = cmacs_clawt_lookup (handle);

  if (conn == NULL)
    return false;

  cmacs_clawt_stop_trying (conn);
  clawt_client_disconnect (conn->client);
  return true;
}

bool
cmacs_clawt_close (uint64_t handle)
{
  if (cmacs_clawt_conns == NULL)
    return false;

  return g_hash_table_remove (cmacs_clawt_conns, &handle) ? true : false;
}

bool
cmacs_clawt_is_connected (uint64_t handle)
{
  CmacsClawtConn *conn = cmacs_clawt_lookup (handle);

  /* The library says so from the moment there is a socket, before the
     daemon has said hello.  */
  return conn != NULL && conn->attempt == NULL
         && clawt_client_is_connected (conn->client);
}

bool
cmacs_clawt_is_reconnecting (uint64_t handle)
{
  CmacsClawtConn *conn = cmacs_clawt_lookup (handle);

  return conn != NULL && (conn->retry != NULL || conn->attempt_limit != NULL);
}

bool
cmacs_clawt_set_auto_reconnect (uint64_t handle, bool enabled)
{
  CmacsClawtConn *conn = cmacs_clawt_lookup (handle);

  if (conn == NULL)
    return false;

  conn->auto_reconnect = enabled ? TRUE : FALSE;

  /* Turning it off ends a retry that is under way, and only that: the
     first connect is not one.  */
  if (!enabled && (conn->retry != NULL || conn->attempt_limit != NULL))
    cmacs_clawt_stop_trying (conn);

  return true;
}

uint64_t
cmacs_clawt_cursor (uint64_t handle)
{
  ClawtClient *client = cmacs_clawt_client (handle);

  return client != NULL ? clawt_client_get_cursor (client) : 0;
}

void
cmacs_clawt_free (char *text)
{
  g_free (text);
}

char *
cmacs_clawt_default_socket_path (void)
{
  return clawt_client_default_socket_path ();
}

char *
cmacs_clawt_handle_list_json (void)
{
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autoptr (JsonNode) root = NULL;
  GHashTableIter iter;
  gpointer value;

  json_builder_begin_array (builder);

  if (cmacs_clawt_conns != NULL)
    {
      g_hash_table_iter_init (&iter, cmacs_clawt_conns);

      while (g_hash_table_iter_next (&iter, NULL, &value))
        {
          CmacsClawtConn *conn = value;

          json_builder_begin_object (builder);
          json_builder_set_member_name (builder, "handle");
          json_builder_add_int_value (builder, (gint64) conn->handle);
          json_builder_set_member_name (builder, "connected");
          json_builder_add_boolean_value (
            builder, cmacs_clawt_is_connected (conn->handle));
          json_builder_set_member_name (builder, "reconnecting");
          json_builder_add_boolean_value (
            builder, cmacs_clawt_is_reconnecting (conn->handle));
          json_builder_set_member_name (builder, "cursor");
          json_builder_add_int_value (
            builder, (gint64) clawt_client_get_cursor (conn->client));
          json_builder_end_object (builder);
        }
    }

  json_builder_end_array (builder);
  root = json_builder_get_root (builder);

  return cmacs_clawt_node_to_json (root);
}


/* ------------------------------------------------------------------
   The library's own enumerations, walked.

   Every one of these exists so a client can offer a set of values
   without naming them, and clawtilla's `make parity' fails a client
   that spells any of the values out: having the list is what makes a
   client able to disagree with it.  So cmacs asks for them here and
   the elisp side renders whatever comes back -- a palette added to
   libclawt appears in the picker with no change on this side.

   There is deliberately no flat "page" family.  clawtilla ships
   clawt_page_count() without a clawt_page_nth() beside it precisely
   because a flat list of eleven pages is not something anyone chooses
   between: a page is reached through its section, so "section" carries
   its pages and that is the only way to walk them.

   Each family answers an array of objects with at least `nick' and
   `label'.  The extra members are the questions a client has to ask
   to draw the thing at all: whether a computer type has a screen
   decides whether the Screen view is offered, and a client that
   guessed would be a copy of the table by another name.
   ------------------------------------------------------------------ */

typedef guint (*CmacsClawtCountFn) (void);
typedef const gchar *(*CmacsClawtNthFn) (guint n);

static void
cmacs_clawt_enum_simple (JsonBuilder *builder, CmacsClawtCountFn count,
                         CmacsClawtNthFn nick, CmacsClawtNthFn label)
{
  guint n;
  guint total = count ();

  for (n = 0; n < total; n++)
    {
      const gchar *nick_text = nick (n);
      const gchar *label_text = label != NULL ? label (n) : NULL;

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder, nick_text);
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder,
                                     label_text != NULL ? label_text
                                                        : nick_text);
      json_builder_end_object (builder);
    }
}

static const gchar *
cmacs_clawt_refused_drafts_nick (guint n)
{
  return clawt_refused_drafts_nick ((ClawtRefusedDrafts) n);
}

static const gchar *
cmacs_clawt_refused_drafts_label (guint n)
{
  return clawt_refused_drafts_label ((ClawtRefusedDrafts) n);
}

static void
cmacs_clawt_enum_sections (JsonBuilder *builder)
{
  guint n;
  guint total = clawt_section_count ();

  for (n = 0; n < total; n++)
    {
      ClawtSection section = clawt_section_nth (n);
      guint pages = clawt_section_page_count (section);
      guint p;

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder, clawt_section_nick (section));
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder, clawt_section_label (section));

      /* The default page matters: a section with more than one page is
         opened on a particular one, and which is the library's call.  */
      json_builder_set_member_name (builder, "default-page");
      json_builder_add_string_value (
        builder, clawt_page_nick (clawt_section_default_page (section)));

      json_builder_set_member_name (builder, "pages");
      json_builder_begin_array (builder);

      for (p = 0; p < pages; p++)
        {
          ClawtPage page = clawt_section_page_nth (section, p);

          json_builder_begin_object (builder);
          json_builder_set_member_name (builder, "nick");
          json_builder_add_string_value (builder, clawt_page_nick (page));
          json_builder_set_member_name (builder, "label");
          json_builder_add_string_value (builder, clawt_page_label (page));
          json_builder_end_object (builder);
        }

      json_builder_end_array (builder);
      json_builder_end_object (builder);
    }
}

static void
cmacs_clawt_enum_computer_types (JsonBuilder *builder)
{
  guint n;
  guint total = clawt_computer_type_count ();

  for (n = 0; n < total; n++)
    {
      ClawtComputerType type = clawt_computer_type_nth (n);

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder,
                                     clawt_computer_type_nth_nick (n));
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder,
                                     clawt_computer_type_nth_label (n));
      json_builder_set_member_name (builder, "machine");
      json_builder_add_boolean_value (builder,
                                      clawt_computer_type_has_machine (type));
      json_builder_set_member_name (builder, "screen");
      json_builder_add_boolean_value (builder,
                                      clawt_computer_type_has_screen (type));
      json_builder_set_member_name (builder, "image");
      json_builder_add_boolean_value (builder,
                                      clawt_computer_type_takes_image (type));
      json_builder_set_member_name (builder, "mounts");
      json_builder_add_boolean_value (
        builder, clawt_computer_type_takes_mounts (type));
      json_builder_set_member_name (builder, "shares-host-paths");
      json_builder_add_boolean_value (
        builder, clawt_computer_type_shares_host_paths (type));
      json_builder_end_object (builder);
    }
}

static void
cmacs_clawt_enum_measure_units (JsonBuilder *builder)
{
  guint n;
  guint total = clawt_measure_unit_count ();

  for (n = 0; n < total; n++)
    {
      ClawtMeasureUnit unit = clawt_measure_unit_nth (n);

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder,
                                     clawt_measure_unit_nick (unit));
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder,
                                     clawt_measure_unit_label (unit));
      json_builder_set_member_name (builder, "min");
      json_builder_add_int_value (builder, clawt_measure_unit_min (unit));
      json_builder_set_member_name (builder, "max");
      json_builder_add_int_value (builder, clawt_measure_unit_max (unit));
      json_builder_set_member_name (builder, "step");
      json_builder_add_int_value (builder, clawt_measure_unit_step (unit));
      json_builder_set_member_name (builder, "preset");
      json_builder_add_int_value (builder, clawt_measure_unit_preset (unit));
      json_builder_end_object (builder);
    }
}

static void
cmacs_clawt_enum_themes (JsonBuilder *builder)
{
  guint n;
  guint total = clawt_appearance_theme_count ();

  for (n = 0; n < total; n++)
    {
      ClawtTheme theme = clawt_appearance_theme_nth (n);

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder,
                                     clawt_appearance_theme_nick (theme));
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder,
                                     clawt_appearance_theme_label (theme));
      json_builder_set_member_name (builder, "dark");
      json_builder_add_boolean_value (builder,
                                      clawt_appearance_theme_is_dark (theme));
      json_builder_set_member_name (builder, "palette");
      json_builder_add_boolean_value (
        builder, clawt_appearance_theme_has_palette (theme));
      json_builder_end_object (builder);
    }
}

static void
cmacs_clawt_enum_import_modes (JsonBuilder *builder)
{
  guint n;
  guint total = clawt_import_mode_count ();

  for (n = 0; n < total; n++)
    {
      ClawtImportMode mode = clawt_import_mode_nth (n);

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder,
                                     clawt_import_mode_nth_nick (n));
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder,
                                     clawt_import_mode_nth_label (n));
      json_builder_set_member_name (builder, "url");
      json_builder_add_boolean_value (builder,
                                      clawt_import_mode_takes_url (mode));
      json_builder_end_object (builder);
    }
}

/* A label for an enumeration the library registers only as a GType.

   Three of the families below -- the browser modes, the policy modes
   and the action classes -- have no `_nth_label' table in libclawt:
   they exist for the config schema, which reads their nicks off the
   GType.  So the label is the nick made readable ("hand_back" becomes
   "Hand back"), which is exactly what the GTK client shows for them
   too, and no word of it is written here.  */
static gchar *
cmacs_clawt_enum_humanise (const gchar *nick)
{
  gchar *label = g_strdup (nick != NULL ? nick : "");
  gchar *p;

  for (p = label; *p != '\0'; p++)
    if (*p == '_' || *p == '-')
      *p = ' ';

  if (*label != '\0')
    *label = g_ascii_toupper (*label);

  return label;
}

/* Walk a registered GEnum, emitting {nick, label} per value in the
   order the type declares them.  The GType is the single source the
   daemon itself validates `agent.set' against (clawt_enum_from_nick),
   so a value offered from here is one saving will accept.  */
static void
cmacs_clawt_enum_gtype (JsonBuilder *builder, GType type)
{
  g_autoptr (GEnumClass) klass = NULL;
  guint n;

  if (!G_TYPE_IS_ENUM (type))
    return;

  klass = g_type_class_ref (type);

  for (n = 0; n < klass->n_values; n++)
    {
      const GEnumValue *value = &klass->values[n];
      g_autofree gchar *label = cmacs_clawt_enum_humanise (value->value_nick);

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder, value->value_nick);
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder, label);
      json_builder_end_object (builder);
    }
}

/* The Fleet page's periods.  The nick is the period's INDEX as text,
   because that is what clawt_usage_period_since() takes back -- the
   library names no period, it numbers them -- and `default' marks the
   one the page opens on (CLAWT_USAGE_PERIOD_DEFAULT).  */
static void
cmacs_clawt_enum_usage_periods (JsonBuilder *builder)
{
  guint n;
  guint total = clawt_usage_period_count ();

  for (n = 0; n < total; n++)
    {
      g_autofree gchar *nick = g_strdup_printf ("%u", n);

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder, nick);
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder, clawt_usage_period_label (n));
      json_builder_set_member_name (builder, "default");
      json_builder_add_boolean_value (builder,
                                      n == CLAWT_USAGE_PERIOD_DEFAULT);
      json_builder_end_object (builder);
    }
}

/* A decision's state.  `decision.list' sends it as the enum's INTEGER
   and libclawt registers no GType for ClawtDecisionState, so this is
   the one family named here -- by the library's own constants, with
   the words the daemon uses for the same outcomes in the `how' of
   `decision.settled'.  `value' is what the reply carries.  */
static const gchar *
cmacs_clawt_decision_state_nick (ClawtDecisionState state)
{
  switch (state)
    {
    case CLAWT_DECISION_OPEN:      return "open";
    case CLAWT_DECISION_ANSWERED:  return "answered";
    case CLAWT_DECISION_DEFAULTED: return "defaulted";
    case CLAWT_DECISION_DISMISSED: return "dismissed";
    default:                       return NULL;
    }
}

static void
cmacs_clawt_enum_decision_states (JsonBuilder *builder)
{
  static const ClawtDecisionState states[] = {
    CLAWT_DECISION_OPEN, CLAWT_DECISION_ANSWERED,
    CLAWT_DECISION_DEFAULTED, CLAWT_DECISION_DISMISSED
  };
  guint n;

  for (n = 0; n < G_N_ELEMENTS (states); n++)
    {
      const gchar *nick = cmacs_clawt_decision_state_nick (states[n]);
      g_autofree gchar *label = cmacs_clawt_enum_humanise (nick);

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder, nick);
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder, label);
      json_builder_set_member_name (builder, "value");
      json_builder_add_int_value (builder, (gint64) states[n]);
      json_builder_end_object (builder);
    }
}

/* A Grok job's state: libclawt's own nick, label, tone and whether it
   needs somebody -- the badge, its colour and the page's count are the
   library's answers, never a table written here.  */
static void
cmacs_clawt_enum_grok_job_states (JsonBuilder *builder)
{
  guint n;

  for (n = 0; n < clawt_grok_job_state_count (); n++)
    {
      ClawtGrokJobState state = clawt_grok_job_state_nth (n);

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder,
                                     clawt_grok_job_state_nth_nick (n));
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder,
                                     clawt_grok_job_state_label (state));
      json_builder_set_member_name (builder, "tone");
      json_builder_add_string_value (builder,
                                     clawt_grok_job_state_tone (state));
      json_builder_set_member_name (builder, "attention");
      json_builder_add_boolean_value (
        builder, clawt_grok_job_state_needs_attention (state));
      json_builder_end_object (builder);
    }
}

/* Who reviews a task.  The two labels are the same choice worded for
   the two places it is offered: on an agent ("Nobody") and on a project,
   where the first value means "whatever its agents say".  */
static void
cmacs_clawt_enum_review_by (JsonBuilder *builder)
{
  guint n;

  for (n = 0; n < clawt_review_by_count (); n++)
    {
      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder, clawt_review_by_nth (n));
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder,
                                     clawt_review_by_nth_label (n, FALSE));
      json_builder_set_member_name (builder, "project-label");
      json_builder_add_string_value (builder,
                                     clawt_review_by_nth_label (n, TRUE));
      json_builder_end_object (builder);
    }
}

/* Who hears about a broken run.  */
static void
cmacs_clawt_enum_incident_recipients (JsonBuilder *builder)
{
  guint n;

  for (n = 0; n < clawt_incident_recipient_count (); n++)
    {
      ClawtIncidentRecipient recipient = clawt_incident_recipient_nth (n);

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (
        builder, clawt_incident_recipient_nick (recipient));
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (
        builder, clawt_incident_recipient_label (recipient));
      json_builder_end_object (builder);
    }
}

/* What a message sent into a running turn does.  The explanation rides
   along because the choice is unreadable without it.  */
static void
cmacs_clawt_enum_steer_policies (JsonBuilder *builder)
{
  guint n;

  for (n = 0; n < clawt_steer_policy_count (); n++)
    {
      ClawtSteerPolicy policy = (ClawtSteerPolicy) n;

      json_builder_begin_object (builder);
      json_builder_set_member_name (builder, "nick");
      json_builder_add_string_value (builder,
                                     clawt_steer_policy_nick (policy));
      json_builder_set_member_name (builder, "label");
      json_builder_add_string_value (builder,
                                     clawt_steer_policy_label (policy));
      json_builder_set_member_name (builder, "explanation");
      json_builder_add_string_value (
        builder, clawt_steer_policy_explanation (policy));
      json_builder_end_object (builder);
    }
}

char *
cmacs_clawt_enum_json (const char *family)
{
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autoptr (JsonNode) root = NULL;

  if (family == NULL)
    return NULL;

  json_builder_begin_array (builder);

  if (g_str_equal (family, "section"))
    cmacs_clawt_enum_sections (builder);
  else if (g_str_equal (family, "computer-type"))
    cmacs_clawt_enum_computer_types (builder);
  else if (g_str_equal (family, "computer-view"))
    cmacs_clawt_enum_simple (builder, clawt_computer_view_count,
                             clawt_computer_view_nth_nick,
                             clawt_computer_view_nth_label);
  else if (g_str_equal (family, "import-mode"))
    cmacs_clawt_enum_import_modes (builder);
  else if (g_str_equal (family, "measure-unit"))
    cmacs_clawt_enum_measure_units (builder);
  else if (g_str_equal (family, "memory-scope"))
    cmacs_clawt_enum_simple (builder, clawt_memory_scope_count,
                             clawt_memory_scope_nth_nick,
                             clawt_memory_scope_nth_label);
  else if (g_str_equal (family, "appearance-scheme"))
    cmacs_clawt_enum_simple (builder, clawt_appearance_scheme_count,
                             clawt_appearance_scheme_nth_nick,
                             clawt_appearance_scheme_nth_label);
  else if (g_str_equal (family, "appearance-theme"))
    cmacs_clawt_enum_themes (builder);
  else if (g_str_equal (family, "relabel"))
    cmacs_clawt_enum_simple (builder, clawt_relabel_count,
                             clawt_relabel_nth_nick, clawt_relabel_nth_label);
  else if (g_str_equal (family, "browser-mode"))
    cmacs_clawt_enum_gtype (builder, CLAWT_TYPE_BROWSER_MODE);
  else if (g_str_equal (family, "policy-mode"))
    cmacs_clawt_enum_gtype (builder, CLAWT_TYPE_POLICY_MODE);
  else if (g_str_equal (family, "action-class"))
    cmacs_clawt_enum_gtype (builder, CLAWT_TYPE_ACTION_CLASS);
  else if (g_str_equal (family, "usage-period"))
    cmacs_clawt_enum_usage_periods (builder);
  else if (g_str_equal (family, "decision-state"))
    cmacs_clawt_enum_decision_states (builder);
  else if (g_str_equal (family, "grok-job-state"))
    cmacs_clawt_enum_grok_job_states (builder);
  else if (g_str_equal (family, "effort"))
    cmacs_clawt_enum_simple (builder, clawt_effort_count, clawt_effort_nth,
                             clawt_effort_nth_label);
  else if (g_str_equal (family, "weekday"))
    cmacs_clawt_enum_simple (builder, clawt_weekday_count, clawt_weekday_nth,
                             clawt_weekday_nth_label);
  else if (g_str_equal (family, "schedule"))
    cmacs_clawt_enum_simple (builder, clawt_schedule_count,
                             clawt_schedule_nth, clawt_schedule_nth_label);
  else if (g_str_equal (family, "resolution"))
    cmacs_clawt_enum_simple (builder, clawt_resolution_count,
                             clawt_resolution_nth, NULL);
  else if (g_str_equal (family, "usage-group"))
    cmacs_clawt_enum_simple (builder, clawt_usage_group_count,
                             clawt_usage_group_nth, clawt_usage_group_label);
  else if (g_str_equal (family, "usage-chart-period"))
    cmacs_clawt_enum_simple (builder, clawt_usage_chart_period_count,
                             clawt_usage_chart_period_nth,
                             clawt_usage_chart_period_label);
  else if (g_str_equal (family, "usage-chart-view"))
    cmacs_clawt_enum_simple (builder, clawt_usage_chart_view_count,
                             clawt_usage_chart_view_nth,
                             clawt_usage_chart_view_label);
  else if (g_str_equal (family, "refused-drafts"))
    cmacs_clawt_enum_simple (builder, clawt_refused_drafts_count,
                             cmacs_clawt_refused_drafts_nick,
                             cmacs_clawt_refused_drafts_label);
  else if (g_str_equal (family, "ack-check-model"))
    cmacs_clawt_enum_simple (builder, clawt_ack_check_model_count,
                             clawt_ack_check_model_nth_value,
                             clawt_ack_check_model_nth_label);
  else if (g_str_equal (family, "review-by"))
    cmacs_clawt_enum_review_by (builder);
  else if (g_str_equal (family, "incident-recipient"))
    cmacs_clawt_enum_incident_recipients (builder);
  else if (g_str_equal (family, "steer-policy"))
    cmacs_clawt_enum_steer_policies (builder);
  else if (g_str_equal (family, "computer-start"))
    cmacs_clawt_enum_simple (builder, clawt_computer_start_count,
                             clawt_computer_start_nth_nick,
                             clawt_computer_start_nth_label);
  else if (g_str_equal (family, "teach-source"))
    cmacs_clawt_enum_simple (builder, clawt_teach_source_count,
                             clawt_teach_source_nth_nick,
                             clawt_teach_source_nth_label);
  else if (g_str_equal (family, "trigger-provider"))
    cmacs_clawt_enum_simple (builder, clawt_trigger_provider_count,
                             clawt_trigger_provider_nth_nick,
                             clawt_trigger_provider_nth_label);
  else if (g_str_equal (family, "trigger-mode"))
    cmacs_clawt_enum_simple (builder, clawt_trigger_mode_count,
                             clawt_trigger_mode_nth_nick,
                             clawt_trigger_mode_nth_label);
  else if (g_str_equal (family, "tool-directory"))
    cmacs_clawt_enum_simple (builder, clawt_tool_directory_mode_count,
                             clawt_tool_directory_mode_nth_nick,
                             clawt_tool_directory_mode_nth_label);
  else if (g_str_equal (family, "crosstalk-summary"))
    cmacs_clawt_enum_gtype (builder, CLAWT_TYPE_CROSSTALK_SUMMARY);
  else if (g_str_equal (family, "crosstalk-summary-to"))
    cmacs_clawt_enum_gtype (builder, CLAWT_TYPE_CROSSTALK_SUMMARY_TO);
  else if (g_str_equal (family, "runtime-network"))
    cmacs_clawt_enum_gtype (builder, CLAWT_TYPE_RUNTIME_NETWORK);
  else if (g_str_equal (family, "confine"))
    cmacs_clawt_enum_gtype (builder, CLAWT_TYPE_CONFINE_MODE);
  else if (g_str_equal (family, "task-state"))
    cmacs_clawt_enum_gtype (builder, CLAWT_TYPE_TASK_STATE);
  else if (g_str_equal (family, "routine-notify"))
    cmacs_clawt_enum_gtype (builder, CLAWT_TYPE_ROUTINE_NOTIFY);
  else
    return NULL;

  json_builder_end_array (builder);
  root = json_builder_get_root (builder);

  return cmacs_clawt_node_to_json (root);
}


/* ------------------------------------------------------------------
   Saved connections.

   clawtilla keeps these in ~/.config/clawtilla/connections.yaml and
   every one of its clients reads that file.  cmacs reads the same one
   through the same functions rather than parsing the YAML itself: a
   profile added in the GTK client is then simply there, and the advice
   shown when a daemon cannot be reached is the identical sentence in
   all three clients rather than three that drifted.
   ------------------------------------------------------------------ */

static void
cmacs_clawt_connection_to_json (JsonBuilder *builder, ClawtConnection *conn)
{
  gboolean local = clawt_connection_is_local (conn);
  g_autofree gchar *described = clawt_connection_describe (conn);

  json_builder_begin_object (builder);
  json_builder_set_member_name (builder, "name");
  json_builder_add_string_value (builder, clawt_connection_get_name (conn));
  json_builder_set_member_name (builder, "local");
  json_builder_add_boolean_value (builder, local);

  /* The description is asked for, not assembled here: it is what hides
     the token, and a second version of that logic is a second chance to
     print one.  */
  json_builder_set_member_name (builder, "describe");
  json_builder_add_string_value (builder, described);

  if (local)
    {
      json_builder_set_member_name (builder, "socket");
      json_builder_add_string_value (builder,
                                     clawt_connection_get_socket_path (conn));
    }
  else
    {
      json_builder_set_member_name (builder, "host");
      json_builder_add_string_value (builder,
                                     clawt_connection_get_host (conn));
      json_builder_set_member_name (builder, "port");
      json_builder_add_int_value (builder, clawt_connection_get_port (conn));
      json_builder_set_member_name (builder, "tls");
      json_builder_add_boolean_value (builder,
                                      clawt_connection_get_tls (conn));
      json_builder_set_member_name (builder, "insecure");
      json_builder_add_boolean_value (
        builder, clawt_connection_get_accept_unknown_certificate (conn));
    }

  json_builder_end_object (builder);
}

char *
cmacs_clawt_connections_path (void)
{
  return clawt_connection_list_default_path ();
}

char *
cmacs_clawt_connections_json (const char *path, char **error)
{
  g_autofree gchar *resolved = NULL;
  g_autoptr (GPtrArray) list = NULL;
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autoptr (JsonNode) root = NULL;
  g_autoptr (GError) local_error = NULL;
  guint i;

  if (path == NULL || *path == '\0')
    {
      resolved = clawt_connection_list_default_path ();
      path = resolved;
    }

  list = clawt_connection_list_load (path, &local_error);

  if (list == NULL)
    {
      /* A missing file is an empty list, not a failure: nobody has
         saved a profile yet, which is the ordinary first run.  */
      if (local_error != NULL && error != NULL)
        *error = g_strdup (local_error->message);

      return NULL;
    }

  json_builder_begin_array (builder);

  for (i = 0; i < list->len; i++)
    cmacs_clawt_connection_to_json (builder,
                                    g_ptr_array_index (list, i));

  json_builder_end_array (builder);
  root = json_builder_get_root (builder);

  return cmacs_clawt_node_to_json (root);
}

uint64_t
cmacs_clawt_connect_profile (const char *path, const char *name,
                             uint64_t cookie, char **error)
{
  g_autofree gchar *resolved = NULL;
  g_autoptr (GPtrArray) list = NULL;
  g_autoptr (GError) local_error = NULL;
  ClawtConnection *found;
  ClawtClient *client;

  if (path == NULL || *path == '\0')
    {
      resolved = clawt_connection_list_default_path ();
      path = resolved;
    }

  list = clawt_connection_list_load (path, &local_error);

  if (list == NULL)
    {
      if (error != NULL)
        *error = g_strdup (local_error != NULL ? local_error->message
                                               : "no saved connections");
      return 0;
    }

  found = clawt_connection_list_find (list, name);

  if (found == NULL)
    {
      if (error != NULL)
        *error = g_strdup_printf ("there is no saved connection called '%s'",
                                  name);
      return 0;
    }

  /* create_client() is what turns a profile into the right kind of
     client -- unix or TCP, with the token and the TLS decision already
     applied.  Rebuilding that here would be a second place for the two
     to disagree about what a profile means.  */
  client = clawt_connection_create_client (found);

  if (client == NULL)
    {
      if (error != NULL)
        *error = g_strdup ("that connection could not be opened");
      return 0;
    }

  return cmacs_clawt_adopt (client, cookie);
}

/* The profile NAME names, out of the saved list.  The list is the
   caller's to free; the connection borrows from it.  */
static ClawtConnection *
cmacs_clawt_named_connection (const char *name, GPtrArray **list_out)
{
  g_autofree gchar *path = clawt_connection_list_default_path ();
  GPtrArray *list = clawt_connection_list_load (path, NULL);

  *list_out = list;

  if (list == NULL || name == NULL)
    return NULL;

  return clawt_connection_list_find (list, name);
}

char *
cmacs_clawt_link_notice (uint64_t handle, const char *name,
                              bool ever_connected, bool remembered)
{
  g_autoptr (GPtrArray) list = NULL;
  ClawtConnection *found = cmacs_clawt_named_connection (name, &list);
  ClawtClient *client = cmacs_clawt_client (handle);
  ClawtDaemonLink link;

  /* `ever_connected' is the whole discriminator between NEVER and LOST,
     and it is the caller's to remember: the client object cannot tell
     them apart after it has been disconnected.  */
  link = clawt_daemon_link_state (client, ever_connected ? TRUE : FALSE);

  /* REMEMBERED is the `from_last' clawt_connection_choose() answered
     when this link was opened by `cmacs-clawtilla-resume': a daemon
     reached from memory and never heard from gets the sentence that
     says so and points at the local one, where a daemon somebody named
     does not.  */
  return clawt_connection_notice_text (link, found,
                                       remembered ? TRUE : FALSE, NULL,
                                       NULL);
}

bool
cmacs_clawt_offer_local (uint64_t handle, const char *name,
                         bool ever_connected, bool remembered)
{
  g_autoptr (GPtrArray) list = NULL;
  ClawtConnection *found = cmacs_clawt_named_connection (name, &list);
  ClawtDaemonLink link
    = clawt_daemon_link_state (cmacs_clawt_client (handle),
                               ever_connected ? TRUE : FALSE);

  return clawt_connection_offer_local (link, found,
                                       remembered ? TRUE : FALSE);
}

/* ------------------------------------------------------------------
   The daemon a client was last on.

   Every clawtilla client opens on the same daemon by the same rule --
   clawt_connection_choose() -- and remembers the one it was switched to
   in the same file, by name only.  cmacs asks that rule rather than
   keeping a variable of its own, so "the daemon I was last on" is the
   same daemon whichever client was used to get there.
   ------------------------------------------------------------------ */

char *
cmacs_clawt_connection_choice_json (char **error)
{
  g_autoptr (ClawtConnection) chosen = NULL;
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autoptr (JsonNode) root = NULL;
  g_autoptr (GError) local_error = NULL;
  g_autofree gchar *notice = NULL;
  g_autofree gchar *described = NULL;
  gboolean from_last = FALSE;

  /* Nothing named: no host, profile or socket.  That leaves the
     remembered profile, then the local daemon -- and a remembered
     profile that no longer exists is the local daemon plus a sentence
     saying so, not an error.  */
  chosen = clawt_connection_choose (NULL, 0, NULL, NULL, NULL, NULL, NULL,
                                    TRUE, &from_last, &notice, &local_error);

  if (chosen == NULL)
    {
      if (error != NULL)
        *error = g_strdup (local_error != NULL
                           ? local_error->message
                           : "no connection could be chosen");
      return NULL;
    }

  described = clawt_connection_describe (chosen);

  json_builder_begin_object (builder);
  json_builder_set_member_name (builder, "name");
  json_builder_add_string_value (builder, clawt_connection_get_name (chosen));
  json_builder_set_member_name (builder, "local");
  json_builder_add_boolean_value (builder,
                                  clawt_connection_is_local (chosen));
  json_builder_set_member_name (builder, "describe");
  json_builder_add_string_value (builder, described);
  json_builder_set_member_name (builder, "from_last");
  json_builder_add_boolean_value (builder, from_last);
  json_builder_set_member_name (builder, "notice");
  if (notice != NULL)
    json_builder_add_string_value (builder, notice);
  else
    json_builder_add_null_value (builder);
  json_builder_end_object (builder);
  root = json_builder_get_root (builder);

  return cmacs_clawt_node_to_json (root);
}

char *
cmacs_clawt_last_load (void)
{
  return clawt_connection_last_load (NULL);
}

bool
cmacs_clawt_last_save (const char *name, char **error)
{
  g_autoptr (GPtrArray) list = NULL;
  g_autoptr (GError) local_error = NULL;
  /* NULL -- no name, or a name that is not a saved profile -- removes
     the record, which is also what a local connection does: the next
     start is on the local daemon.  */
  ClawtConnection *found = cmacs_clawt_named_connection (name, &list);

  /* The daemon this process is on now, beside the one it starts on
     next: what `clawtilla-office' and other followers read.  Losing it
     loses a convenience, so a failure is not this call's.  */
  {
    g_autoptr (GError) ignored = NULL;

    clawt_connection_current_save (NULL, found, &ignored);
  }

  if (clawt_connection_last_save (NULL, found, &local_error))
    return true;

  if (error != NULL)
    *error = g_strdup (local_error != NULL ? local_error->message
                                           : "could not be remembered");
  return false;
}

/* ------------------------------------------------------------------
   Pairing.

   clawt_connection_new_paired() blocks for as long as the far end
   takes.  It runs on a context of its own, so it is safe on a worker --
   and a worker is the only place it may run here, because the caller's
   thread is the editor's and under `--gowl' the compositor's.

   The job carries strings and one integer cookie, never a pointer into
   anything Lisp owns.  GTask delivers the callback on the context the
   task was created under, which is the cmacs GLib context, so the reply
   reaches Lisp on the main thread like every other one.
   ------------------------------------------------------------------ */

typedef struct
{
  gchar    *name;
  gchar    *host;
  gchar    *code;
  gchar    *device_name;
  guint16   port;
  gboolean  tls;
  gboolean  accept_unknown_certificate;
  uint64_t  cookie;
} CmacsClawtPairJob;

static void
cmacs_clawt_pair_job_free (gpointer data)
{
  CmacsClawtPairJob *job = data;

  g_free (job->name);
  g_free (job->host);
  /* The code is single-use and already spent or refused by now, but it
     is still a credential while it sits in freed memory.  */
  if (job->code != NULL)
    memset (job->code, 0, strlen (job->code));
  g_free (job->code);
  g_free (job->device_name);
  g_free (job);
}

static void
cmacs_clawt_pair_worker (GTask *task, gpointer source, gpointer data,
                         GCancellable *cancellable)
{
  CmacsClawtPairJob *job = data;
  GError *error = NULL;
  ClawtConnection *connection;

  (void) source;
  (void) cancellable;

  /* Asked before the code is spent, because the code works once: a
     connections file the token could not be written to is a reason not to
     pair, not something to learn afterwards.  */
  if (!clawt_connection_list_check (NULL, &error))
    {
      g_task_return_error (task, error);
      return;
    }

  connection = clawt_connection_new_paired (job->name, job->host, job->port,
                                            job->tls,
                                            job->accept_unknown_certificate,
                                            job->code, job->device_name,
                                            &error);

  if (connection == NULL)
    {
      g_task_return_error (task, error);
      return;
    }

  g_task_return_pointer (task, connection,
                         (GDestroyNotify) clawt_connection_free);
}

/* Back on the main thread: keep the profile, then say what it is
   called.  Saving is what makes a pairing last -- the token exists only
   in this profile -- so a save that fails is reported as the failure it
   is rather than as a pairing that worked.  */
static void
cmacs_clawt_on_paired (GObject *source, GAsyncResult *result, gpointer data)
{
  CmacsClawtPairJob *job = g_task_get_task_data (G_TASK (result));
  g_autoptr (GError) error = NULL;
  g_autoptr (ClawtConnection) connection = NULL;
  g_autoptr (GPtrArray) list = NULL;
  g_autofree gchar *path = clawt_connection_list_default_path ();
  g_autofree gchar *reply = NULL;
  ClawtConnection *existing;

  (void) source;
  (void) data;

  connection = g_task_propagate_pointer (G_TASK (result), &error);

  if (connection == NULL)
    {
      cmacs_clawt_deliver_reply (job->cookie, NULL,
                                 error != NULL ? error->message
                                               : "pairing failed");
      return;
    }

  /* No file is an empty list; NULL is a file that cannot be read, and a
     list without what is in it would be saved over the other profiles.  */
  list = clawt_connection_list_load (path, &error);

  if (list == NULL)
    {
      cmacs_clawt_deliver_reply (job->cookie, NULL,
                                 error != NULL ? error->message
                                               : "the profiles cannot be read");
      return;
    }

  /* Pairing again under a name that exists replaces that profile: its
     old token is the one being superseded.  */
  existing = clawt_connection_list_find (
    list, clawt_connection_get_name (connection));

  if (existing != NULL)
    g_ptr_array_remove (list, existing);

  g_ptr_array_add (list, clawt_connection_copy (connection));

  if (!clawt_connection_list_save (path, list, &error))
    {
      cmacs_clawt_deliver_reply (job->cookie, NULL,
                                 error != NULL ? error->message
                                               : "the profile was not saved");
      return;
    }

  /* Through the JSON builder rather than a format string: a profile
     name is whatever somebody typed, and g_strescape's octal escapes
     are not JSON.  */
  {
    g_autoptr (JsonBuilder) builder = json_builder_new ();
    g_autoptr (JsonNode) root = NULL;

    json_builder_begin_object (builder);
    json_builder_set_member_name (builder, "name");
    json_builder_add_string_value (builder,
                                   clawt_connection_get_name (connection));
    json_builder_end_object (builder);
    root = json_builder_get_root (builder);
    reply = cmacs_clawt_node_to_json (root);
  }

  cmacs_clawt_deliver_reply (job->cookie, reply, NULL);
}

bool
cmacs_clawt_pair (const char *name, const char *host, int port, bool tls,
                  bool accept_unknown_certificate, const char *code,
                  const char *device_name, uint64_t cookie)
{
  CmacsClawtPairJob *job;
  GTask *task;

  if (host == NULL || *host == '\0' || code == NULL || *code == '\0'
      || port < 0 || port > G_MAXUINT16)
    return false;

  job = g_new0 (CmacsClawtPairJob, 1);
  job->name = (name != NULL && *name != '\0') ? g_strdup (name) : NULL;
  job->host = g_strdup (host);
  job->code = g_strdup (code);
  job->device_name = (device_name != NULL && *device_name != '\0')
                     ? g_strdup (device_name) : NULL;
  job->port = (guint16) port;
  job->tls = tls ? TRUE : FALSE;
  job->accept_unknown_certificate = accept_unknown_certificate ? TRUE : FALSE;
  job->cookie = cookie;

  task = g_task_new (NULL, NULL, cmacs_clawt_on_paired, NULL);
  g_task_set_task_data (task, job, cmacs_clawt_pair_job_free);
  g_task_run_in_thread (task, cmacs_clawt_pair_worker);
  g_object_unref (task);

  return true;
}

#endif /* HAVE_CMACS_CLAWTILLA */
