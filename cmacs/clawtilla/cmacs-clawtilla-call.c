/* cmacs-clawtilla-call.c -- talking to an agent out loud

Copyright (C) 2026 Zach Podbielniak

This file is part of GNU Emacs.

SPDX-License-Identifier: AGPL-3.0-or-later  */

#include <config.h>

#ifdef HAVE_CMACS_CLAWTILLA

/* Sees <clawtilla.h>, never lisp.h.  See cmacs-clawtilla.h.

   The daemon hears and speaks for the agent; what a client adds is the
   microphone, the speaker and, when they are turned on, a picture a
   second of the camera or the screen.  All of that is libclawt's
   (clawt-call-phone.h, clawt-call-source.h) and the sound runs on
   GStreamer's own threads, so nothing here waits for anything.

   One call at a time in this process: there is one microphone, and one
   person.  */
#include <clawtilla.h>
#include <ai-glib.h>
#include <glib.h>
#include <json-glib/json-glib.h>

#include "cmacs-clawtilla.h"
#include "cmacs-clawtilla-ask.h"

#define CALL_SOURCES (CLAWT_CALL_PICTURE_SCREEN + 1)

typedef struct
{
  guint            serial;      /* which call, for what answers late */
  uint64_t         handle;
  ClawtClient     *client;      /* a ref */
  char            *agent;
  char            *id;          /* the daemon's; NULL until it answered */
  char            *leaves;      /* the machine the sound is sent to */
  gboolean         connected;
  gboolean         muted;
  char            *input;
  char            *output;
  gboolean         echo_cancel;
  ClawtCallPhone  *phone;
  ClawtCallSource *source[CALL_SOURCES];
} Held;

static Held *held;
static guint serials;

/* What was asked for and not answered yet.  */
typedef struct
{
  guint    serial;
  uint64_t cookie;
} Asked;

/* ------------------------------------------------------------------
   Ending.
   ------------------------------------------------------------------ */

/* Tell the daemon KIND about the call ID; nobody waits for the answer.  */
static void
tell (ClawtClient *client, const char *kind, const char *id, int on)
{
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  json_builder_begin_object (builder);
  ask_put (builder, "call", id);
  if (on >= 0)
    ask_put_bool (builder, "on", on != 0);
  json_builder_end_object (builder);
  clawt_client_request_async (client, kind, json_builder_get_root (builder),
                              NULL, NULL, NULL);
}

static void
source_stop (Held *call, ClawtCallPicture from)
{
  if (call->source[from] == NULL)
    return;

  g_signal_handlers_disconnect_by_data (call->source[from], call);
  clawt_call_source_stop (call->source[from]);
  g_clear_object (&call->source[from]);

  /* The agent no longer has what it last saw.  */
  if (call->phone != NULL)
    clawt_call_phone_send_picture (call->phone, from, NULL);
}

/* Say that something about the call changed.  Lisp runs in here, and may
   hang up or call somebody else: nothing of a Held is used after it.  */
static void
changed (uint64_t handle, const char *state, const char *text)
{
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autofree char *json = NULL;

  json_builder_begin_object (builder);
  ask_put (builder, "state", state);
  ask_put (builder, "text", text);
  json_builder_end_object (builder);
  json = ask_finish (builder);
  cmacs_clawt_deliver_event (handle, "client.call", json);
}

/* Close the microphone, the camera and the screen, and forget the call.
   SAY tells the daemon as well; a phone that hangs up does that by
   itself, by closing its connection.  */
static void
let_go (gboolean say)
{
  Held *call = held;
  guint i;

  if (call == NULL)
    return;

  held = NULL;

  for (i = 0; i < CALL_SOURCES; i++)
    source_stop (call, (ClawtCallPicture) i);

  if (call->phone != NULL)
    {
      g_signal_handlers_disconnect_by_data (call->phone, call);
      clawt_call_phone_hang_up (call->phone, NULL);
      g_object_unref (call->phone);
    }

  if (say && call->id != NULL && clawt_client_is_connected (call->client))
    tell (call->client, "call.hangup", call->id, -1);

  g_object_unref (call->client);
  g_free (call->agent);
  g_free (call->id);
  g_free (call->leaves);
  g_free (call->input);
  g_free (call->output);
  g_free (call);
}

static void
on_phone_connected (ClawtCallPhone *phone, gpointer data)
{
  Held *call = data;

  (void) phone;
  call->connected = TRUE;
  changed (call->handle, "connected", NULL);
}

static void
on_phone_ended (ClawtCallPhone *phone, const gchar *reason, gpointer data)
{
  Held *call = data;
  uint64_t handle = call->handle;
  g_autofree char *why = g_strdup (reason);

  (void) phone;
  let_go (FALSE);
  changed (handle, "ended", why);
}

/* ------------------------------------------------------------------
   Beginning.
   ------------------------------------------------------------------ */

static void
on_answered (GObject *source, GAsyncResult *result, gpointer data)
{
  g_autofree Asked *asked = data;
  ClawtClient *client = CLAWT_CLIENT (source);
  g_autoptr (GError) error = NULL;
  g_autoptr (JsonNode) reply
    = clawt_client_request_finish (client, result, &error);
  JsonObject *answer = clawt_ipc_reply_object (reply);
  const gchar *id = ask_str (answer, "call");
  const gchar *token = ask_str (answer, "token");
  g_autoptr (AiLocalAudioTransport) devices = NULL;
  g_autofree char *json = NULL;
  GMainContext *context;

  if (held == NULL || held->serial != asked->serial)
    {
      /* Hung up while it was being set up: nobody is coming.  */
      if (id != NULL)
        tell (client, "call.hangup", id, -1);
      cmacs_clawt_deliver_reply (asked->cookie, NULL,
                                 "hung up before it was answered");
      return;
    }

  if (id == NULL || token == NULL)
    {
      let_go (FALSE);
      cmacs_clawt_deliver_reply (asked->cookie, NULL,
                                 error != NULL ? error->message
                                 : "the daemon did not say which call it is");
      return;
    }

  held->id = g_strdup (id);
  held->leaves = g_strdup (ask_str (answer, "leaves"));
  if (held->agent == NULL)
    held->agent = g_strdup (ask_str (answer, "agent"));

  /* The phone and the devices live on the context they are made under,
     and a callback has no thread default of its own.  */
  context = clawt_client_get_context (client);
  g_main_context_push_thread_default (context);
  devices = g_object_new (AI_TYPE_LOCAL_AUDIO_TRANSPORT,
                          "input", held->input, "output", held->output,
                          "echo-cancel", held->echo_cancel, NULL);
  held->phone = clawt_call_phone_new (client, G_OBJECT (devices));
  g_signal_connect (held->phone, "connected",
                    G_CALLBACK (on_phone_connected), held);
  g_signal_connect (held->phone, "ended", G_CALLBACK (on_phone_ended), held);
  /* Muted before it was answered: nothing may leave at all.  */
  clawt_call_phone_set_muted (held->phone, held->muted);
  if (held->muted)
    tell (client, "call.mute", id, TRUE);
  clawt_call_phone_pick_up (held->phone, id, token);
  g_main_context_pop_thread_default (context);

  json = cmacs_clawt_call_state ();
  cmacs_clawt_deliver_reply (asked->cookie, json != NULL ? json : "{}", NULL);
}

/* Call AGENT over the connection HANDLE or, with RING, take the call
   that ring is.  INPUT and OUTPUT are GStreamer descriptions, NULL for
   the desktop's own microphone and speaker.  Returns why not, or NULL
   when COOKIE will be answered.  */
const char *
cmacs_clawt_call_open (uint64_t handle, const char *agent, const char *ring,
                       const char *input, const char *output,
                       bool echo_cancel, uint64_t cookie)
{
  ClawtClient *client = cmacs_clawt_borrow_client (handle);
  g_autoptr (JsonBuilder) builder = NULL;
  Asked *asked;

  if (held != NULL)
    return "You are on a call already";
  if (client == NULL || !clawt_client_is_connected (client))
    return "There is no connection to the daemon";
  if (agent == NULL && ring == NULL)
    return "Nobody to call";

  held = g_new0 (Held, 1);
  held->serial = ++serials;
  held->handle = handle;
  held->client = g_object_ref (client);
  held->agent = g_strdup (agent);
  held->input = g_strdup (input);
  held->output = g_strdup (output);
  held->echo_cancel = echo_cancel;

  builder = json_builder_new ();
  json_builder_begin_object (builder);
  ask_put (builder, ring != NULL ? "ring" : "agent",
           ring != NULL ? ring : agent);
  json_builder_end_object (builder);

  asked = g_new0 (Asked, 1);
  asked->serial = held->serial;
  asked->cookie = cookie;
  clawt_client_request_async (client, ring != NULL ? "call.answer"
                                                   : "call.start",
                              json_builder_get_root (builder), NULL,
                              on_answered, asked);
  return NULL;
}

/* ------------------------------------------------------------------
   During.
   ------------------------------------------------------------------ */

char *
cmacs_clawt_call_state (void)
{
  g_autoptr (JsonBuilder) builder = NULL;

  if (held == NULL)
    return NULL;

  builder = json_builder_new ();
  json_builder_begin_object (builder);
  ask_put_int (builder, "handle", (gint64) held->handle);
  ask_put (builder, "agent", held->agent);
  ask_put (builder, "call", held->id);
  ask_put (builder, "leaves", held->leaves);
  ask_put_bool (builder, "connected", held->connected);
  ask_put_bool (builder, "muted", held->muted);
  ask_put_bool (builder, "camera",
                held->source[CLAWT_CALL_PICTURE_CAMERA] != NULL);
  ask_put_bool (builder, "screen",
                held->source[CLAWT_CALL_PICTURE_SCREEN] != NULL);
  json_builder_end_object (builder);
  return ask_finish (builder);
}

bool
cmacs_clawt_call_mute (bool muted)
{
  if (held == NULL)
    return false;

  /* Here first: nothing leaves this machine while muted, whatever the
     daemon knows.  */
  held->muted = muted;
  if (held->phone != NULL)
    clawt_call_phone_set_muted (held->phone, muted);
  if (held->id != NULL)
    tell (held->client, "call.mute", held->id, muted);
  return true;
}

bool
cmacs_clawt_call_hang_up (void)
{
  uint64_t handle;

  if (held == NULL)
    return false;

  handle = held->handle;
  let_go (TRUE);
  changed (handle, "ended", NULL);
  return true;
}

static void
on_picture (ClawtCallSource *source, GBytes *jpeg, gpointer data)
{
  Held *call = data;

  if (call->phone != NULL)
    clawt_call_phone_send_picture (call->phone,
                                   clawt_call_source_get_from (source), jpeg);
}

static void
on_source_stopped (ClawtCallSource *source, const gchar *reason,
                   gpointer data)
{
  Held *call = data;
  uint64_t handle = call->handle;
  g_autofree char *why = g_strdup (reason);

  source_stop (call, clawt_call_source_get_from (source));
  changed (handle, "picture-off", why);
}

static void
on_source_started (GObject *object, GAsyncResult *result, gpointer data)
{
  g_autofree Asked *asked = data;
  ClawtCallSource *source = CLAWT_CALL_SOURCE (object);
  ClawtCallPicture from = clawt_call_source_get_from (source);
  g_autoptr (GError) error = NULL;
  gboolean on = clawt_call_source_start_finish (source, result, &error);

  if (held == NULL || held->serial != asked->serial
      || held->source[from] != source)
    {
      /* Turned off, or hung up, while the desktop was asking.  */
      cmacs_clawt_deliver_reply (asked->cookie, NULL, "turned off again");
      return;
    }

  if (!on)
    source_stop (held, from);
  cmacs_clawt_deliver_reply (asked->cookie, on ? "{}" : NULL,
                             on ? NULL
                             : g_error_matches (error, G_IO_ERROR,
                                                G_IO_ERROR_CANCELLED)
                             ? "nothing was picked"
                             : error != NULL ? error->message
                             : "it did not turn on");
}

/* Show the agent the camera, or with SCREEN a screen the person picks;
   INPUT as in `open'.  Returns why not, or NULL when COOKIE will be
   answered.  */
const char *
cmacs_clawt_call_show (bool screen, const char *input, uint64_t cookie)
{
  ClawtCallPicture from = screen ? CLAWT_CALL_PICTURE_SCREEN
                                 : CLAWT_CALL_PICTURE_CAMERA;
  GMainContext *context;
  Asked *asked;

  if (held == NULL || !held->connected)
    return "You are not on a call";
  if (held->source[from] != NULL)
    return "That is shown already";

  asked = g_new0 (Asked, 1);
  asked->serial = held->serial;
  asked->cookie = cookie;
  context = clawt_client_get_context (held->client);
  g_main_context_push_thread_default (context);
  held->source[from] = clawt_call_source_new (from, input);
  g_signal_connect (held->source[from], "picture", G_CALLBACK (on_picture),
                    held);
  g_signal_connect (held->source[from], "stopped",
                    G_CALLBACK (on_source_stopped), held);
  clawt_call_source_start_async (held->source[from], NULL, NULL,
                                 on_source_started, asked);
  g_main_context_pop_thread_default (context);
  return NULL;
}

bool
cmacs_clawt_call_hide (bool screen)
{
  ClawtCallPicture from = screen ? CLAWT_CALL_PICTURE_SCREEN
                                 : CLAWT_CALL_PICTURE_CAMERA;

  if (held == NULL || held->source[from] == NULL)
    return false;

  source_stop (held, from);
  return true;
}

/* CLIENT lost its daemon, or is being closed (GONE, when no Lisp may
   run): the call went with it.  */
void
cmacs_clawt_call_lost (ClawtClient *client, bool gone)
{
  uint64_t handle;

  if (held == NULL || held->client != client)
    return;

  handle = held->handle;
  let_go (FALSE);
  if (!gone)
    changed (handle, "ended", "the daemon went away");
}

/* ------------------------------------------------------------------
   A whole conversation.

   One reply is one frame and a frame has a limit, so a long one is read
   back a page at a time; the library knows how (clawt-history-pages.h).
   ------------------------------------------------------------------ */

typedef struct
{
  uint64_t           cookie;
  ClawtHistoryPages *pages;
} History;

static void history_next (ClawtClient *client, History *history);

static void
on_history_page (GObject *source, GAsyncResult *result, gpointer data)
{
  History *history = data;
  g_autoptr (GError) error = NULL;
  g_autoptr (JsonNode) reply
    = clawt_client_request_finish (CLAWT_CLIENT (source), result, &error);

  if (clawt_history_pages_take (history->pages, reply, error))
    {
      history_next (CLAWT_CLIENT (source), history);
      return;
    }

  cmacs_clawt_deliver_reply (history->cookie, NULL,
                             error != NULL ? error->message
                             : "the conversation could not be read");
  clawt_history_pages_unref (history->pages);
  g_free (history);
}

static void
history_next (ClawtClient *client, History *history)
{
  JsonNode *payload = clawt_history_pages_next (history->pages);
  g_autoptr (JsonBuilder) builder = NULL;
  g_autofree char *caveat = NULL;
  g_autofree char *json = NULL;
  GPtrArray *messages;
  guint i;

  if (payload != NULL)
    {
      clawt_client_request_async (client, "room.history", payload, NULL,
                                  on_history_page, history);
      return;
    }

  builder = json_builder_new ();
  messages = clawt_history_pages_get_messages (history->pages);
  caveat = clawt_history_pages_dup_caveat (history->pages);
  json_builder_begin_object (builder);
  ask_put (builder, "room", clawt_history_pages_get_room (history->pages));
  ask_put (builder, "caveat", caveat);
  json_builder_set_member_name (builder, "messages");
  json_builder_begin_array (builder);

  for (i = 0; messages != NULL && i < messages->len; i++)
    {
      ClawtMessage *message = g_ptr_array_index (messages, i);

      json_builder_begin_object (builder);
      ask_put (builder, "sender", clawt_message_get_sender_id (message));
      ask_put_int (builder, "ts", clawt_message_get_timestamp (message));
      ask_put (builder, "body", clawt_message_get_body (message));
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  json_builder_end_object (builder);
  json = ask_finish (builder);
  cmacs_clawt_deliver_reply (history->cookie, json, NULL);
  clawt_history_pages_unref (history->pages);
  g_free (history);
}

bool
cmacs_clawt_history (uint64_t handle, const char *room, const char *as,
                     uint64_t cookie)
{
  ClawtClient *client = cmacs_clawt_borrow_client (handle);
  History *history;

  if (client == NULL || room == NULL || *room == '\0')
    return false;

  history = g_new0 (History, 1);
  history->cookie = cookie;
  history->pages = clawt_history_pages_new (room, as);
  history_next (client, history);
  return true;
}

#endif /* HAVE_CMACS_CLAWTILLA */
