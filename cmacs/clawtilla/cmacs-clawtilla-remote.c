/* cmacs-clawtilla-remote.c -- remote view: showing the screen to an agent

Copyright (C) 2026 Zach Podbielniak

This file is part of GNU Emacs.

SPDX-License-Identifier: AGPL-3.0-or-later  */

#include <config.h>

#ifdef HAVE_CMACS_CLAWTILLA

/* Sees <clawtilla.h>, never lisp.h.  See cmacs-clawtilla.h.

   Two things that keep state per connection and are libclawt's to keep:
   the verification prompts and the remote-view host.  Both hang on the
   ClawtClient by name.  The host holds a reference to that client, so
   `cmacs_clawt_remote_forget' has to take them off before the client is
   let go.  */
#include <clawtilla.h>
#include <glib.h>
#include <json-glib/json-glib.h>

#include "cmacs-clawtilla.h"
#include "cmacs-clawtilla-ask.h"

#define PROMPTS_KEY "cmacs-verify-prompts"
#define HOST_KEY    "cmacs-view-host"

void
cmacs_clawt_remote_forget (ClawtClient *client)
{
  ClawtViewHost *host = g_object_get_data (G_OBJECT (client), HOST_KEY);

  if (host != NULL)
    g_signal_handlers_disconnect_matched (host, G_SIGNAL_MATCH_ID,
                                          g_signal_lookup
                                            ("changed", CLAWT_TYPE_VIEW_HOST),
                                          0, NULL, NULL, NULL);

  g_object_set_data (G_OBJECT (client), HOST_KEY, NULL);
  g_object_set_data (G_OBJECT (client), PROMPTS_KEY, NULL);
}

/* ------------------------------------------------------------------
   Device verification.
   ------------------------------------------------------------------ */

static ClawtVerifyPrompts *
prompts_of (uint64_t handle)
{
  ClawtClient *client = cmacs_clawt_borrow_client (handle);
  ClawtVerifyPrompts *prompts;

  if (client == NULL)
    return NULL;

  prompts = g_object_get_data (G_OBJECT (client), PROMPTS_KEY);

  if (prompts == NULL)
    {
      prompts = clawt_verify_prompts_new ();
      g_object_set_data_full (G_OBJECT (client), PROMPTS_KEY, prompts,
                              (GDestroyNotify) clawt_verify_prompts_free);
    }

  return prompts;
}

/* The members that draw PROMPT.  */
static void
put_prompt (JsonBuilder *builder, ClawtVerifyPrompt *prompt)
{
  const gchar *const *answers = clawt_verify_prompt_get_answers (prompt);
  g_autofree gchar *heading = clawt_verify_prompt_heading (prompt);
  g_autofree gchar *decimals = clawt_verify_prompt_decimals_line (prompt);
  bool sent = clawt_verify_prompt_get_sent (prompt) != NULL;
  guint i;

  ask_put (builder, "id", clawt_verify_prompt_get_decision_id (prompt));
  ask_put (builder, "agent", clawt_verify_prompt_get_agent (prompt));
  ask_put (builder, "heading", heading);
  ask_put (builder, "status", clawt_verify_prompt_status (prompt));
  ask_put (builder, "hint", clawt_verify_prompt_get_hint (prompt));
  ask_put (builder, "decimals", decimals);
  ask_put_bool (builder, "sent", sent);
  ask_put_bool (builder, "compare", clawt_verify_prompt_get_stage (prompt)
                                    == CLAWT_VERIFY_STAGE_COMPARE);

  json_builder_set_member_name (builder, "emoji");
  json_builder_begin_array (builder);

  for (i = 0; i < clawt_verify_prompt_get_emoji_count (prompt); i++)
    {
      json_builder_begin_object (builder);
      ask_put (builder, "symbol",
               clawt_verify_prompt_get_emoji_symbol (prompt, i));
      ask_put (builder, "name", clawt_verify_prompt_get_emoji_name (prompt, i));
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);

  /* An answer on its way offers no second one.  */
  json_builder_set_member_name (builder, "answers");
  json_builder_begin_array (builder);

  for (i = 0; !sent && answers != NULL && answers[i] != NULL; i++)
    {
      json_builder_begin_object (builder);
      ask_put (builder, "wire", answers[i]);
      ask_put (builder, "label", clawt_verify_answer_label (answers[i]));
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
}

static void
put_change (JsonBuilder *builder, const ClawtVerifyChange *change)
{
  json_builder_begin_object (builder);
  ask_put (builder, "change",
           change->kind == CLAWT_VERIFY_CHANGE_OPEN ? "open"
           : change->kind == CLAWT_VERIFY_CHANGE_UPDATE ? "update"
           : "close");
  ask_put (builder, "outcome", change->outcome_text);

  if (change->prompt != NULL)
    put_prompt (builder, change->prompt);

  json_builder_end_object (builder);
}

char *
cmacs_clawt_verify_list (uint64_t handle, const char *decisions_json)
{
  ClawtVerifyPrompts *prompts = prompts_of (handle);
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autoptr (JsonParser) parser = json_parser_new ();
  g_autoptr (GPtrArray) changes = NULL;
  JsonNode *root;
  guint i;

  if (prompts == NULL || decisions_json == NULL
      || !json_parser_load_from_data (parser, decisions_json, -1, NULL))
    return NULL;

  root = json_parser_get_root (parser);

  /* A listing that is no list says nothing about what is open; taken as
     an empty one it would close every prompt.  */
  if (root == NULL || !JSON_NODE_HOLDS_ARRAY (root))
    return NULL;

  changes = clawt_verify_prompts_take_list (prompts,
                                            json_node_get_array (root), NULL);
  json_builder_begin_array (builder);

  for (i = 0; changes != NULL && i < changes->len; i++)
    put_change (builder, g_ptr_array_index (changes, i));

  json_builder_end_array (builder);
  return ask_finish (builder);
}

char *
cmacs_clawt_verify_settled (uint64_t handle, const char *id,
                            const char *answer)
{
  ClawtVerifyPrompts *prompts = prompts_of (handle);
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  ClawtVerifyChange *change;

  if (prompts == NULL)
    return NULL;

  change = clawt_verify_prompts_take_settled (prompts, id, answer);
  json_builder_begin_array (builder);

  if (change != NULL)
    {
      put_change (builder, change);
      clawt_verify_change_free (change);
    }

  json_builder_end_array (builder);
  return ask_finish (builder);
}

void
cmacs_clawt_verify_dismiss (uint64_t handle, const char *id)
{
  ClawtVerifyPrompts *prompts = prompts_of (handle);

  if (prompts != NULL)
    clawt_verify_prompts_dismiss (prompts, id);
}

/* ------------------------------------------------------------------
   Remote view.

   The library does all of it: which tools exist, the deny list, serving
   the calls on its own workers, the log.  A call to cmacs's own MCP
   server comes back in through the socket like any other client's, so
   the privacy rules see it as one.
   ------------------------------------------------------------------ */

static void
on_view_changed (ClawtViewHost *host, const gchar *room, gpointer data)
{
  uint64_t *handle = data;
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autofree char *json = NULL;

  (void) host;

  json_builder_begin_object (builder);
  ask_put (builder, "subject", room);
  json_builder_end_object (builder);
  json = ask_finish (builder);
  cmacs_clawt_deliver_event (*handle, "client.view", json);
}

static void
free_closure_data (gpointer data, GClosure *closure)
{
  (void) closure;
  g_free (data);
}

/* The connection's host, made on first use when MAKE.  */
static ClawtViewHost *
host_of (uint64_t handle, bool make)
{
  ClawtClient *client = cmacs_clawt_borrow_client (handle);
  ClawtViewHost *host;
  uint64_t *key;

  if (client == NULL)
    return NULL;

  host = g_object_get_data (G_OBJECT (client), HOST_KEY);

  if (host != NULL || !make)
    return host;

  host = clawt_view_host_new (client);
  key = g_new (uint64_t, 1);
  *key = handle;
  g_signal_connect_data (host, "changed", G_CALLBACK (on_view_changed), key,
                         free_closure_data, 0);
  g_object_set_data_full (G_OBJECT (client), HOST_KEY, host, g_object_unref);
  return host;
}

static ClawtViewLease *
lease_of (ClawtViewHost *host, const char *room, const char *agent)
{
  if (host == NULL)
    return NULL;

  if (room != NULL)
    return clawt_view_host_get_lease (host, room);

  return agent != NULL ? clawt_view_host_get_agent_lease (host, agent) : NULL;
}

bool
cmacs_clawt_view_follow (uint64_t handle)
{
  ClawtViewHost *host = host_of (handle, true);

  if (host == NULL)
    return false;

  clawt_view_host_refresh (host);
  return true;
}

static char *
lease_json (ClawtViewHost *host, ClawtViewLease *lease)
{
  g_autofree gchar *label = clawt_view_lease_label (lease);
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  json_builder_begin_object (builder);
  ask_put (builder, "id", clawt_view_lease_get_id (lease));
  ask_put (builder, "room", clawt_view_lease_get_room (lease));
  ask_put (builder, "agent", clawt_view_lease_get_agent (lease));
  ask_put (builder, "label", label);
  ask_put (builder, "color",
           clawt_view_tone_color (clawt_view_lease_tone (lease)));
  ask_put_bool (builder, "drive", clawt_view_lease_get_drive (lease));
  ask_put_bool (builder, "mine", clawt_view_host_is_mine (host, lease));
  json_builder_end_object (builder);
  return ask_finish (builder);
}

char *
cmacs_clawt_view_lease (uint64_t handle, const char *room, const char *agent)
{
  ClawtViewHost *host = host_of (handle, false);
  ClawtViewLease *lease = lease_of (host, room, agent);

  return lease != NULL ? lease_json (host, lease) : NULL;
}

static void
on_offered (GObject *source, GAsyncResult *result, gpointer data)
{
  uint64_t *cookie = data;
  g_autoptr (GError) error = NULL;
  g_autoptr (ClawtViewLease) lease
    = clawt_view_host_offer_finish (CLAWT_VIEW_HOST (source), result, &error);
  g_autofree char *json = lease != NULL
    ? lease_json (CLAWT_VIEW_HOST (source), lease) : NULL;

  cmacs_clawt_deliver_reply (*cookie, json,
                             json != NULL ? NULL
                             : error != NULL ? error->message
                             : "remote view did not turn on");
  g_free (cookie);
}

bool
cmacs_clawt_view_offer (uint64_t handle, const char *room, const char *agent,
                        bool drive, uint64_t cookie)
{
  ClawtViewHost *host = host_of (handle, true);
  uint64_t *key;

  if (host == NULL)
    return false;

  key = g_new (uint64_t, 1);
  *key = cookie;
  clawt_view_host_offer_async (host, room, agent, drive, NULL, on_offered,
                               key);
  return true;
}

bool
cmacs_clawt_view_withdraw (uint64_t handle, const char *room,
                           const char *agent)
{
  ClawtViewHost *host = host_of (handle, false);
  ClawtViewLease *lease = lease_of (host, room, agent);

  if (lease == NULL)
    return false;

  clawt_view_host_withdraw (host, lease);
  return true;
}

bool
cmacs_clawt_view_withdraw_all (uint64_t handle)
{
  /* Made when there is none: this ends leases other clients made.  */
  ClawtViewHost *host = host_of (handle, true);

  if (host == NULL)
    return false;

  clawt_view_host_withdraw_all (host);
  return true;
}

static void
on_context (GObject *source, GAsyncResult *result, gpointer data)
{
  uint64_t *cookie = data;
  g_autofree gchar *line
    = clawt_view_host_context_finish (CLAWT_VIEW_HOST (source), result);
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autofree char *json = NULL;

  json_builder_begin_object (builder);
  ask_put (builder, "line", line);
  json_builder_end_object (builder);
  json = ask_finish (builder);
  cmacs_clawt_deliver_reply (*cookie, json, NULL);
  g_free (cookie);
}

bool
cmacs_clawt_view_context (uint64_t handle, const char *room,
                          const char *agent, uint64_t cookie)
{
  ClawtViewHost *host = host_of (handle, false);
  ClawtViewLease *lease = lease_of (host, room, agent);
  uint64_t *key;

  if (lease == NULL || !clawt_view_host_is_mine (host, lease))
    return false;

  key = g_new (uint64_t, 1);
  *key = cookie;
  clawt_view_host_context_async (host, lease, NULL, on_context, key);
  return true;
}

#endif /* HAVE_CMACS_CLAWTILLA */
