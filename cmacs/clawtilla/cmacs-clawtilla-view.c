/* Clawtilla fleet client for CMacs -- questions behind the pages added since 0.53.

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

/* Sees <clawtilla.h>, never lisp.h.  See cmacs-clawtilla.h.  */
#include <clawtilla.h>
#include <glib.h>
#include <json-glib/json-glib.h>

#include "cmacs-clawtilla.h"
#include "cmacs-clawtilla-ask.h"

/* Every function here is one question (see cmacs-clawtilla-render.c):
   values in, and whatever libclawt says about them out.  */

#define ASK_OBJECT(builder)                                     \
  g_autoptr (JsonBuilder) builder = json_builder_new ();        \
  json_builder_begin_object (builder)

#define ASK_ANSWER(builder)                     \
  json_builder_end_object (builder);            \
  return ask_finish (builder)

/* -- Faces (clawt-face.h).  -- */

/* An agent's face: its shape, colour and picture as SVG text.  SIZE is
   in pixels.  "initials" has no shape, and then no svg.  */
static char *
ask_face (JsonObject *args)
{
  const gchar *id = ask_str (args, "id");
  const gchar *color = ask_str (args, "color");
  gint64 size = CLAMP (ask_int (args, "size"), 8, 512);
  ClawtFacePose pose = { 0, 0, 0 };
  gint shape;
  ASK_OBJECT (builder);

  shape = clawt_face_resolve (id != NULL ? id : "", ask_str (args, "face"));
  pose.blink = ask_bool (args, "shut") ? 1.0 : 0.0;
  /* Hundredths: the arguments are strings, integers and booleans.  */
  pose.look_y = CLAMP (ask_int (args, "look"), -100, 100) / 100.0;
  ask_put (builder, "shape", shape >= 0 ? clawt_face_shape_name (shape) : NULL);
  ask_put (builder, "label",
           shape >= 0 ? clawt_face_shape_label (shape) : "Initials");

  if (shape >= 0 && color != NULL && *color != '\0')
    {
      /* Not animated: librsvg draws one frame, and the animation is
         CSS.  A blink is drawn as a second picture instead.  */
      g_autofree gchar *svg
        = clawt_face_svg (shape, color, (guint) size, &pose,
                          clawt_face_seed (id != NULL ? id : ""), FALSE);

      ask_put (builder, "svg", svg);
    }
  else
    ask_put (builder, "svg", NULL);

  ASK_ANSWER (builder);
}

/* Every shape, with its name and label.  */
static char *
ask_face_shapes (JsonObject *args)
{
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  guint i;

  (void) args;
  json_builder_begin_array (builder);

  for (i = 0; i < clawt_face_shape_count (); i++)
    {
      json_builder_begin_object (builder);
      ask_put (builder, "name", clawt_face_shape_name ((gint) i));
      ask_put (builder, "label", clawt_face_shape_label ((gint) i));
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  return ask_finish (builder);
}

static char *
ask_face_random (JsonObject *args)
{
  gint shape = 0;
  const gchar *color = NULL;
  ASK_OBJECT (builder);

  (void) args;
  clawt_face_pick_random (&shape, &color);
  ask_put (builder, "face", clawt_face_shape_name (shape));
  ask_put (builder, "color", color);
  ASK_ANSWER (builder);
}

/* How many milliseconds from T until this agent next blinks.  */
static char *
ask_face_next_blink (JsonObject *args)
{
  const gchar *id = ask_str (args, "id");
  gint64 now = ask_int (args, "t");

  return ask_number (clawt_face_next_blink
                     (clawt_face_seed (id != NULL ? id : ""), now) - now);
}

/* -- Agents and teams (clawt-team.h, clawt-board.h).  -- */

static char *
ask_ephemeral_badge (JsonObject *args)
{
  const gchar *tone = NULL;
  g_autofree gchar *tooltip = NULL;
  JsonObject *agent = ask_obj (args, "agent");
  ASK_OBJECT (builder);

  if (agent == NULL || !clawt_ephemeral_badge_for (agent, &tone, &tooltip))
    return NULL;

  ask_put (builder, "tone", tone);
  ask_put (builder, "tooltip", tooltip);
  ASK_ANSWER (builder);
}

static char *
ask_team_tags_label (JsonObject *args)
{
  JsonObject *team = ask_obj (args, "team");

  return team != NULL ? clawt_team_tags_label (team) : NULL;
}

static char *
ask_team_tags (JsonObject *args)
{
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  guint i;

  (void) args;
  json_builder_begin_array (builder);

  for (i = 0; i < clawt_team_tag_count (); i++)
    {
      const ClawtTeamTagInfo *tag = clawt_team_tag_nth (i);

      json_builder_begin_object (builder);
      ask_put (builder, "name", tag->name);
      ask_put (builder, "label", tag->label);
      ask_put (builder, "description", tag->description);
      ask_put_bool (builder, "unique", tag->unique);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  return ask_finish (builder);
}

/* -- Plan allowances (clawt-provider-usage.h).  -- */

static void
ask_put_window (JsonBuilder *builder, JsonObject *window, gint64 now,
                guint width)
{
  g_autofree gchar *value = clawt_usage_window_value_label (window);
  g_autofree gchar *reset = clawt_usage_window_reset_label (window, now);
  g_autofree gchar *meter = NULL;
  gdouble remaining = 0;

  json_builder_begin_object (builder);
  ask_put (builder, "label",
           json_object_get_string_member_with_default (window, "label", ""));
  ask_put (builder, "value", value);
  ask_put (builder, "reset", reset);
  ask_put (builder, "tone",
           clawt_allowance_level_tone (clawt_usage_window_level (window)));

  if (clawt_usage_window_remaining (window, &remaining))
    meter = clawt_usage_meter_text (remaining, width);

  ask_put (builder, "meter", meter);
  json_builder_end_object (builder);
}

/* One provider login and its windows, worded.  */
static char *
ask_usage_login (JsonObject *args)
{
  JsonObject *login = ask_obj (args, "login");
  gint64 now = ask_now_seconds (args);
  guint width = (guint) CLAMP (ask_int (args, "width"), 4, 60);
  g_autofree gchar *title = NULL;
  g_autofree gchar *status = NULL;
  JsonArray *windows;
  guint i;
  ASK_OBJECT (builder);

  if (login == NULL)
    return NULL;

  title = clawt_usage_login_title (login);
  status = clawt_usage_login_status_label (login, now);
  ask_put (builder, "title", title);
  ask_put (builder, "status", status);
  ask_put (builder, "tone",
           clawt_allowance_level_tone (clawt_usage_login_level (login)));
  json_builder_set_member_name (builder, "windows");
  json_builder_begin_array (builder);
  windows = ask_arr (login, "windows");

  for (i = 0; windows != NULL && i < json_array_get_length (windows); i++)
    {
      JsonNode *node = json_array_get_element (windows, i);

      if (JSON_NODE_HOLDS_OBJECT (node))
        ask_put_window (builder, json_node_get_object (node), now, width);
    }

  json_builder_end_array (builder);
  ASK_ANSWER (builder);
}

/* -- Container limits and use (clawt-container-usage.h).  -- */

static char *
ask_container_detail (JsonObject *args)
{
  JsonObject *agent = ask_obj (args, "agent");

  return agent != NULL ? clawt_container_agent_detail (agent) : NULL;
}

static char *
ask_container_pressure (JsonObject *args)
{
  JsonObject *agent = ask_obj (args, "agent");

  return agent != NULL
         ? clawt_container_memory_pressure_text (ask_str (args, "id"), agent)
         : NULL;
}

static char *
ask_container_oom (JsonObject *args)
{
  JsonObject *incident = ask_obj (args, "incident");

  return incident != NULL ? clawt_container_oom_notice (incident) : NULL;
}

/* The limit keys, with what each says when left to inherit.  LIMITS is
   an agent's `container_limits'.  */
static char *
ask_container_limits (JsonObject *args)
{
  JsonObject *limits = ask_obj (args, "limits");
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  const gchar *key;
  guint i;

  json_builder_begin_array (builder);

  for (i = 0; (key = clawt_container_limit_key_nth (i)) != NULL; i++)
    {
      g_autofree gchar *placeholder
        = clawt_container_limits_field_placeholder (key, limits);
      g_autofree gchar *inherit
        = clawt_container_limits_inherit_for (limits, key);

      json_builder_begin_object (builder);
      ask_put (builder, "key", key);
      ask_put (builder, "placeholder", placeholder);
      ask_put (builder, "inherit", inherit);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  return ask_finish (builder);
}

/* -- Notes of a changed configuration (clawt-change.h).  -- */

static char *
ask_change_note (JsonObject *args)
{
  ClawtChangeKind kind;
  ASK_OBJECT (builder);

  if (!clawt_change_kind_from_nick (ask_str (args, "change"), &kind))
    return NULL;

  ask_put (builder, "icon", clawt_change_kind_icon (kind));
  ask_put (builder, "label", clawt_change_kind_label (kind));
  ASK_ANSWER (builder);
}

/* -- The office (clawt-office-presence.h).  -- */

static char *
ask_office_roster (JsonObject *args)
{
  JsonObject *participant = ask_obj (args, "participant");
  ClawtOfficeActivity activity;
  g_autofree gchar *line = NULL;
  ASK_OBJECT (builder);

  if (participant == NULL)
    return NULL;

  line = clawt_office_roster_line (participant, ask_now_seconds (args));
  ask_put (builder, "line", line);

  if (clawt_office_activity_from_nick (ask_str (participant, "activity"),
                                       &activity))
    {
      ask_put (builder, "activity", clawt_office_activity_label (activity));
      ask_put (builder, "tone", clawt_office_activity_tone (activity));
    }

  ASK_ANSWER (builder);
}

/* -- The integration broker (clawt-broker.h).  -- */

static char *
ask_broker_view (JsonObject *args)
{
  JsonObject *status = ask_obj (args, "status");
  g_autofree gchar *caption = NULL;
  ASK_OBJECT (builder);

  caption = clawt_broker_serve_caption (status);
  ask_put (builder, "open_url", clawt_broker_status_open_url (status));
  ask_put (builder, "serve_caption", caption);
  ASK_ANSWER (builder);
}

/* -- Linked fleets (clawt-fed-view.h, clawt-fed-grant.h).  -- */

static char *
ask_fed_peer (JsonObject *args)
{
  JsonObject *peer = ask_obj (args, "peer");
  g_autofree gchar *title = NULL;
  g_autofree gchar *summary = NULL;
  g_autofree gchar *weather = NULL;
  g_autofree gchar *spark = NULL;
  const gchar *tone;
  ASK_OBJECT (builder);

  if (peer == NULL)
    return NULL;

  title = clawt_fed_peer_title (peer);
  summary = clawt_fed_peer_summary (peer);
  weather = clawt_fed_weather_line (peer);
  spark = clawt_fed_traffic_spark (peer);
  tone = clawt_fed_badge_tone (ask_str (peer, "health_tone"));
  ask_put (builder, "title", title);
  ask_put (builder, "summary", summary);
  ask_put (builder, "weather", weather);
  ask_put (builder, "spark", spark);
  ask_put (builder, "glyph", clawt_fed_health_glyph (ask_str (peer, "health")));
  ask_put (builder, "tone", tone);
  ASK_ANSWER (builder);
}

static char *
ask_fed_audit (JsonObject *args)
{
  JsonObject *entry = ask_obj (args, "entry");

  return entry != NULL
         ? clawt_fed_audit_line (entry, ask_now_seconds (args)) : NULL;
}

static char *
ask_fed_chips (JsonObject *args)
{
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autoptr (GPtrArray) chips = NULL;
  JsonArray *fleets = ask_arr (args, "fleets");
  guint i;

  json_builder_begin_array (builder);
  chips = fleets != NULL ? clawt_fed_filter_chips (fleets) : NULL;

  for (i = 0; chips != NULL && i < chips->len; i++)
    {
      const ClawtFedChip *chip = g_ptr_array_index (chips, i);

      json_builder_begin_object (builder);
      ask_put (builder, "kind", chip->kind);
      ask_put (builder, "label", chip->label);
      ask_put (builder, "term", chip->term);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  return ask_finish (builder);
}

static char *
ask_fed_matches (JsonObject *args)
{
  JsonObject *fleet = ask_obj (args, "fleet");
  JsonArray *terms = ask_arr (args, "terms");
  g_autoptr (GPtrArray) list = g_ptr_array_new ();
  guint i;

  if (fleet == NULL)
    return NULL;

  for (i = 0; terms != NULL && i < json_array_get_length (terms); i++)
    {
      JsonNode *node = json_array_get_element (terms, i);

      if (JSON_NODE_HOLDS_VALUE (node)
          && json_node_get_value_type (node) == G_TYPE_STRING)
        g_ptr_array_add (list, (gpointer) json_node_get_string (node));
    }

  g_ptr_array_add (list, NULL);
  return clawt_fed_filter_matches (fleet, (gchar **) list->pdata,
                                   ask_bool (args, "hidden"))
         ? g_strdup ("t") : NULL;
}

static char *
ask_fed_agent (JsonObject *args)
{
  JsonObject *agent = ask_obj (args, "agent");
  const gchar *tone = NULL;
  const gchar *presence;
  ASK_OBJECT (builder);

  if (agent == NULL)
    return NULL;

  presence = clawt_fed_agent_presence (agent, &tone);
  ask_put (builder, "presence", presence);
  ask_put (builder, "tone", tone);
  ASK_ANSWER (builder);
}

/* What a room or a sender of another fleet is called, NULL for ours.  */
static char *
ask_fed_room (JsonObject *args)
{
  const gchar *room = ask_str (args, "room");
  g_autofree gchar *title = NULL;
  g_autofree gchar *banner = NULL;
  ASK_OBJECT (builder);

  if (room == NULL)
    return NULL;

  title = clawt_fed_room_title (room);
  banner = clawt_fed_room_banner (room, ask_arr (args, "fleets"));

  if (title == NULL && banner == NULL)
    return NULL;

  ask_put (builder, "title", title);
  ask_put (builder, "banner", banner);
  ASK_ANSWER (builder);
}

static char *
ask_fed_sender (JsonObject *args)
{
  const gchar *sender = ask_str (args, "sender");

  return sender != NULL ? clawt_fed_sender_label (sender) : NULL;
}

static char *
ask_fed_ref (JsonObject *args)
{
  const gchar *ref = ask_str (args, "ref");
  g_autofree gchar *agent = NULL;
  g_autofree gchar *alias = NULL;
  ASK_OBJECT (builder);

  if (ref == NULL || !clawt_fed_ref_parse (ref, &agent, &alias))
    return NULL;

  ask_put (builder, "agent", agent);
  ask_put (builder, "alias", alias);
  ASK_ANSWER (builder);
}

static char *
ask_fed_delivery (JsonObject *args)
{
  return g_strdup (clawt_fed_delivery_label (ask_str (args, "state")));
}

static char *
ask_fed_tiers (JsonObject *args)
{
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  guint i;

  (void) args;
  json_builder_begin_array (builder);

  for (i = 0; i < clawt_fed_tier_count (); i++)
    {
      ClawtFedTier tier = clawt_fed_tier_nth (i);

      json_builder_begin_object (builder);
      ask_put (builder, "nick", clawt_fed_tier_nick (tier));
      ask_put (builder, "label", clawt_fed_tier_label (tier));
      ask_put (builder, "summary", clawt_fed_tier_summary (tier));
      ask_put (builder, "tone", clawt_fed_tier_tone (tier));
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  return ask_finish (builder);
}

/* The fields of a grant: name, kind, help, and an enum's nicknames.  */
static char *
ask_fed_grant_fields (JsonObject *args)
{
  static const char *const kinds[] = { "bool", "int", "enum", "list" };
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  guint i;

  (void) args;
  json_builder_begin_array (builder);

  for (i = 0; i < clawt_fed_grant_field_count (); i++)
    {
      ClawtFedFieldKind kind = clawt_fed_grant_field_kind (i);

      json_builder_begin_object (builder);
      ask_put (builder, "name", clawt_fed_grant_field_name (i));
      ask_put (builder, "kind",
               (guint) kind < G_N_ELEMENTS (kinds) ? kinds[kind] : "list");
      ask_put (builder, "doc", clawt_fed_grant_field_doc (i));

      if (kind == CLAWT_FED_FIELD_ENUM)
        {
          g_autoptr (GTypeClass) klass
            = g_type_class_ref (clawt_fed_grant_field_enum_type (i));
          const GEnumClass *values = G_ENUM_CLASS (klass);
          guint v;

          json_builder_set_member_name (builder, "choices");
          json_builder_begin_array (builder);

          for (v = 0; v < values->n_values; v++)
            json_builder_add_string_value (builder,
                                           values->values[v].value_nick);

          json_builder_end_array (builder);
        }

      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  return ask_finish (builder);
}

/* -- Writing a message.  -- */

/* The mention being typed at the end of TEXT: its prefix and who it could
   still become, or null when none is being typed.  `@all' is offered
   last, and never beside a member who is called that.  */
static char *
ask_mention (JsonObject *args)
{
  const gchar *text = ask_str (args, "text");
  JsonArray *names = ask_arr (args, "members");
  g_autoptr (GPtrArray) members = g_ptr_array_new ();
  g_autoptr (GPtrArray) found = NULL;
  g_autofree gchar *prefix = NULL;
  guint i;
  ASK_OBJECT (builder);

  prefix = clawt_mention_prefix_at (text != NULL ? text : "",
                                    text != NULL ? strlen (text) : 0);

  /* NULL is "not writing one"; "" is "the @ has just been typed".  */
  if (prefix == NULL)
    return NULL;

  for (i = 0; names != NULL && i < json_array_get_length (names); i++)
    {
      JsonNode *node = json_array_get_element (names, i);

      if (JSON_NODE_HOLDS_VALUE (node)
          && json_node_get_value_type (node) == G_TYPE_STRING)
        g_ptr_array_add (members, (gpointer) json_node_get_string (node));
    }

  found = clawt_mention_candidates (prefix, members);
  ask_put (builder, "prefix", prefix);
  json_builder_set_member_name (builder, "candidates");
  json_builder_begin_array (builder);

  for (i = 0; found != NULL && i < found->len; i++)
    json_builder_add_string_value (builder, g_ptr_array_index (found, i));

  if (g_ascii_strncasecmp (CLAWT_MENTION_ALL, prefix, strlen (prefix)) == 0
      && (found == NULL
          || !g_ptr_array_find_with_equal_func (found, CLAWT_MENTION_ALL,
                                                g_str_equal, NULL)))
    json_builder_add_string_value (builder, CLAWT_MENTION_ALL);

  json_builder_end_array (builder);
  ASK_ANSWER (builder);
}

/* What was being written in ROOM on PROFILE, from the file every client
   shares; with TEXT, what is being written now ("" forgets it).  */
static char *
ask_draft (JsonObject *args)
{
  g_autofree gchar *key = clawt_draft_key (ask_str (args, "profile"),
                                           ask_str (args, "room"));
  const gchar *text = ask_str (args, "text");

  if (key == NULL)
    return NULL;

  if (text != NULL)
    {
      /* A draft is a convenience: losing one is not worth an error.  */
      clawt_draft_store_set (NULL, key, *text != '\0' ? text : NULL, NULL);
      return NULL;
    }

  return clawt_draft_store_get (NULL, key);
}

/* A merged delivery's note as its sections, or null for an ordinary one. */
static char *
ask_merge_split (JsonObject *args)
{
  g_autofree gchar *preface = NULL;
  g_auto (GStrv) labels = NULL;
  g_auto (GStrv) texts = NULL;
  guint n = clawt_merge_split (ask_str (args, "body"), &preface, &labels,
                               &texts);
  guint i;
  ASK_OBJECT (builder);

  if (n == 0)
    return NULL;

  ask_put (builder, "preface", preface);
  json_builder_set_member_name (builder, "sections");
  json_builder_begin_array (builder);

  for (i = 0; i < n; i++)
    {
      json_builder_begin_object (builder);
      ask_put (builder, "label", labels[i]);
      ask_put (builder, "text", texts[i]);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  ASK_ANSWER (builder);
}

/* What AGENT and PEER said to each other, out of a `room.history'.  */
static char *
ask_exchange (JsonObject *args)
{
  g_autoptr (JsonArray) between = NULL;
  g_autofree gchar *title = NULL;
  ASK_OBJECT (builder);

  if (ask_arr (args, "messages") == NULL)
    return NULL;

  between = clawt_chat_exchange (ask_arr (args, "messages"),
                                 ask_str (args, "agent"),
                                 ask_str (args, "peer"));
  title = clawt_chat_exchange_title (ask_str (args, "agent"),
                                     ask_str (args, "peer"));
  ask_put (builder, "title", title);
  json_builder_set_member_name (builder, "messages");

  if (between != NULL)
    json_builder_add_value (builder,
                            json_node_init_array (json_node_alloc (), between));
  else
    json_builder_add_null_value (builder);

  ASK_ANSWER (builder);
}

/* -- Choosing.  -- */

/* A model fallback list as `agent.set' takes it, or why it is not one. */
static char *
ask_fallbacks (JsonObject *args)
{
  g_autoptr (GError) error = NULL;
  g_autoptr (GPtrArray) list
    = clawt_model_fallback_parse_list (ask_str (args, "text"), &error);
  g_autofree gchar *text = NULL;
  ASK_OBJECT (builder);

  text = list != NULL ? clawt_model_fallback_list_to_string (list) : NULL;
  ask_put (builder, "text", text);
  ask_put (builder, "error", error != NULL ? error->message : NULL);
  ASK_ANSWER (builder);
}

/* What the network setting means beside this confinement.  */
static char *
ask_network (JsonObject *args)
{
  const gchar *network = ask_str (args, "network");
  ASK_OBJECT (builder);

  ask_put (builder, "label", clawt_egress_network_choice_label (network));
  ask_put (builder, "explanation",
           clawt_egress_network_choice_explanation (network));
  ask_put (builder, "notice",
           clawt_egress_network_notice (network, ask_str (args, "confine")));
  ASK_ANSWER (builder);
}

/* -- clawtilla 0.82 and 0.83: sessions, reactions, emoji, rehearsals,
      provenance and the VNC viewer.  -- */

/* What a session's row says about where it was forked from
   (clawt-session-store.h), or nothing for a session nobody forked.
   SESSION is one `session.list' element as the daemon sent it.  */
static char *
ask_session_lineage (JsonObject *args)
{
  JsonObject *session = ask_obj (args, "session");

  return session != NULL ? clawt_session_lineage_label (session) : NULL;
}

/* A message's reactions as chips: one per emoji in the order each was
   first put on, its count, who put it on, the emoji's names, and
   whether the operator's own is among them (clicking that one takes it
   back, as in the GTK client) -- and libclawt's one-line summary.
   REACTIONS is the `reactions' member of a `room.history' entry.  */
static char *
ask_reactions (JsonObject *args)
{
  JsonNode *node = args != NULL ? json_object_get_member (args, "reactions")
                                : NULL;
  g_autoptr (GPtrArray) reactions = clawt_reactions_from_json (node);
  g_autoptr (GPtrArray) order = g_ptr_array_new ();
  g_autofree gchar *summary = NULL;
  guint i;
  ASK_OBJECT (builder);

  if (reactions == NULL || reactions->len == 0)
    return NULL;

  for (i = 0; i < reactions->len; i++)
    {
      const gchar *emoji
        = clawt_reaction_get_emoji (g_ptr_array_index (reactions, i));

      if (!g_ptr_array_find_with_equal_func (order, emoji, g_str_equal, NULL))
        g_ptr_array_add (order, (gpointer) emoji);
    }

  summary = clawt_reaction_summary (reactions);
  ask_put (builder, "summary", summary);
  json_builder_set_member_name (builder, "chips");
  json_builder_begin_array (builder);

  for (i = 0; i < order->len; i++)
    {
      const gchar *emoji = g_ptr_array_index (order, i);
      g_autoptr (GString) who = g_string_new (NULL);
      g_autofree gchar *names = clawt_emoji_describe (emoji);
      gint64 count = 0;
      gboolean mine = FALSE;
      guint j;

      for (j = 0; j < reactions->len; j++)
        {
          ClawtReaction *one = g_ptr_array_index (reactions, j);

          if (g_strcmp0 (clawt_reaction_get_emoji (one), emoji) != 0)
            continue;

          if (who->len > 0)
            g_string_append (who, ", ");

          g_string_append (who, clawt_reaction_get_sender_name (one));
          mine = mine || g_strcmp0 (clawt_reaction_get_sender_id (one),
                                    "user") == 0;
          count++;
        }

      json_builder_begin_object (builder);
      ask_put (builder, "emoji", emoji);
      ask_put_int (builder, "count", count);
      ask_put (builder, "who", who->str);
      ask_put (builder, "names", names);
      ask_put_bool (builder, "mine", mine);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  ASK_ANSWER (builder);
}

/* The `:shortcode' being typed at the end of TEXT, and what completes
   it.  NULL when no completion should open: the colon has to start a
   word and be followed by CLAWT_EMOJI_COMPLETE_MIN shortcode characters
   (clawt_emoji_prefix_at), so "12:30" and "http://" stay quiet.  START
   is where the colon is, in bytes; each candidate carries its glyph,
   its first shortcode when it has one, its name and the row label every
   client shows.  */
static char *
ask_emoji_complete (JsonObject *args)
{
  const gchar *text = ask_str (args, "text");
  gsize length = text != NULL ? strlen (text) : 0;
  gsize start = 0;
  g_autofree gchar *prefix = NULL;
  g_autoptr (GPtrArray) found = NULL;
  guint i;
  ASK_OBJECT (builder);

  prefix = clawt_emoji_prefix_at (text != NULL ? text : "", length, &start);

  if (prefix == NULL)
    return NULL;

  found = clawt_emoji_complete (prefix, 0);
  ask_put (builder, "prefix", prefix);
  ask_put_int (builder, "start", (gint64) start);
  json_builder_set_member_name (builder, "candidates");
  json_builder_begin_array (builder);

  for (i = 0; found != NULL && i < found->len; i++)
    {
      const LcEmojiInfo *info = g_ptr_array_index (found, i);
      g_autofree gchar *shortcode = lc_emoji_info_dup_shortcode (info);
      g_autofree gchar *label = clawt_emoji_choice_label (info);

      json_builder_begin_object (builder);
      ask_put (builder, "glyph", lc_emoji_info_get_glyph (info));
      ask_put (builder, "shortcode", shortcode);
      ask_put (builder, "name", lc_emoji_info_get_name (info));
      ask_put (builder, "label", label);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  ASK_ANSWER (builder);
}

/* TEXT with each complete, known `:shortcode:' turned into its emoji;
   what every client does on send.  Code spans and fences are left as
   typed.  */
static char *
ask_emoji_expand (JsonObject *args)
{
  return clawt_emoji_expand (ask_str (args, "text"));
}

/* The one emoji TEXT stands for as a reaction -- an emoji, or a
   shortcode with or without colons -- or nothing when it is not exactly
   one.  Asked before `message.react' so a typo is named here.  */
static char *
ask_emoji_key (JsonObject *args)
{
  return clawt_emoji_reaction_key (ask_str (args, "text"));
}

/* One rehearsal's line (clawt-rehearsal.h): SUMMARY is a
   `rehearsal.list' entry or a report.  `running' is whether it may be
   cancelled -- and so may not be removed.  */
static char *
ask_rehearsal_summary (JsonObject *args)
{
  JsonObject *summary = ask_obj (args, "summary");
  g_autofree gchar *line = NULL;
  ASK_OBJECT (builder);

  if (summary == NULL)
    return NULL;

  line = clawt_rehearsal_summary_line (summary);
  ask_put (builder, "line", line);
  ask_put_bool (builder, "running",
                clawt_rehearsal_state_is_running (
                  json_object_has_member (summary, "state")
                  && JSON_NODE_HOLDS_VALUE (
                       json_object_get_member (summary, "state"))
                  ? json_object_get_string_member (summary, "state")
                  : NULL));
  ASK_ANSWER (builder);
}

/* Return true if LINE of a rehearsal report is a held call: its first
   word, past the indent, is a disposition libclawt calls held.  */
static gboolean
rehearsal_line_is_held (const gchar *line)
{
  const gchar *p = line;
  g_autofree gchar *word = NULL;

  while (*p == ' ')
    p++;

  word = g_strndup (p, strcspn (p, " "));
  return clawt_rehearsal_disposition_is_held (word);
}

/* A whole rehearsal report as text (clawt_rehearsal_render_text), its
   summary line, whether it is running, and which lines are held calls,
   0-based -- the lines the GTK client tags.  A held call's line and the
   quoted body under it (indented deeper than any call line) are held,
   inside the "what would have left the fleet" section, which runs from
   its title to the next blank line.  The title is matched by the words
   libclawt's own renderer writes, here and nowhere in the Elisp.  */
static char *
ask_rehearsal_report (JsonObject *args)
{
  JsonObject *report = ask_obj (args, "report");
  g_autofree gchar *text = NULL;
  g_autofree gchar *line = NULL;
  g_auto (GStrv) lines = NULL;
  gboolean in_section = FALSE;
  gboolean after_held = FALSE;
  guint i;
  ASK_OBJECT (builder);

  if (report == NULL)
    return NULL;

  text = clawt_rehearsal_render_text (report);
  line = clawt_rehearsal_summary_line (report);
  lines = g_strsplit (text != NULL ? text : "", "\n", -1);
  ask_put (builder, "line", line);
  ask_put (builder, "text", text);
  ask_put_bool (builder, "running",
                clawt_rehearsal_state_is_running (
                  json_object_has_member (report, "state")
                  && JSON_NODE_HOLDS_VALUE (
                       json_object_get_member (report, "state"))
                  ? json_object_get_string_member (report, "state")
                  : NULL));
  json_builder_set_member_name (builder, "held");
  json_builder_begin_array (builder);

  for (i = 0; lines[i] != NULL; i++)
    {
      gboolean held;

      if (g_str_has_prefix (lines[i], "What would have left the fleet"))
        {
          in_section = TRUE;
          after_held = FALSE;
          continue;
        }

      if (lines[i][0] == '\0')
        {
          in_section = FALSE;
          after_held = FALSE;
          continue;
        }

      held = rehearsal_line_is_held (lines[i]);

      if (!held && in_section && after_held
          && g_str_has_prefix (lines[i], "            "))
        held = TRUE;
      else
        after_held = held;

      if (held)
        json_builder_add_int_value (builder, (gint64) i);
    }

  json_builder_end_array (builder);
  ASK_ANSWER (builder);
}

/* Which file and line the line INDEX (from 0) of the unified diff DIFF
   is, for asking why it is there (clawt_provenance_diff_locate).
   Nothing for a removed line, a header or a line outside a hunk.  */
static char *
ask_diff_locate (JsonObject *args)
{
  const gchar *diff = ask_str (args, "diff");
  gint64 index = ask_int (args, "index");
  g_autofree gchar *path = NULL;
  guint line = 0;
  ASK_OBJECT (builder);

  if (diff == NULL || index < 0
      || !clawt_provenance_diff_locate (diff, (guint) index, &path, &line))
    return NULL;

  ask_put (builder, "path", path);
  ask_put_int (builder, "line", (gint64) line);
  ASK_ANSWER (builder);
}

/* A `provenance.why' answer as `clawtilla why' prints it, every hop of
   the chain with TREE.  */
static char *
ask_why_text (JsonObject *args)
{
  JsonObject *answer = ask_obj (args, "answer");

  return answer != NULL
         ? clawt_provenance_render_text (answer, ask_bool (args, "tree"))
         : NULL;
}

bool
cmacs_clawt_vnc_viewer_launch (const char *uri, const char *password,
                               char **error)
{
  g_autoptr (GError) local = NULL;

  if (error != NULL)
    *error = NULL;

  /* Only ever a vnc://host:port address, password or not: without one
     the library hands the address to remote-viewer as it is, and an
     address the daemon did not mean is not something to open.  */
  if (uri == NULL || !clawt_vnc_parse_uri (uri, NULL, NULL))
    {
      if (error != NULL)
        *error = g_strdup_printf ("'%s' is not a vnc://host:port address",
                                  uri != NULL ? uri : "");
      return false;
    }

  /* The password reaches remote-viewer through a private .vv file the
     library writes and removes, never through its command line.  */
  if (clawt_vnc_viewer_launch (uri, password, &local))
    return true;

  if (error != NULL)
    *error = g_strdup (local != NULL ? local->message
                                     : "the viewer did not start");
  return false;
}

/* -- The roster's words (clawt-roster.h).  -- */

/* What one agent row says beyond its state: `activity' (idle, working or
   waiting on its own background work), and for a waiting one the `label'
   and the `tip' that says on what and since when.  */
static char *
ask_roster_agent (JsonObject *args)
{
  JsonObject *agent = ask_obj (args, "agent");
  gint64 now = ask_now_seconds (args);
  g_autofree gchar *label = NULL;
  g_autofree gchar *tip = NULL;

  if (agent == NULL)
    return NULL;

  label = clawt_roster_agent_waiting_label (agent, now);
  tip = clawt_roster_agent_tip (agent, now);

  {
    ASK_OBJECT (builder);
    ask_put (builder, "activity",
             clawt_enum_to_nick (CLAWT_TYPE_AGENT_ACTIVITY,
                                 (gint) clawt_roster_agent_activity (agent)));
    ask_put (builder, "label", label);
    ask_put (builder, "tip", tip);
    ASK_ANSWER (builder);
  }
}

/* One frame of the waiting mark; TICK counts up for ever.  */
static char *
ask_roster_dots (JsonObject *args)
{
  return g_strdup (clawt_roster_dots_frame ((guint) ask_int (args, "tick")));
}

static char *
ask_roster_waiting (JsonObject *args)
{
  JsonArray *agents = ask_arr (args, "agents");

  return agents != NULL && clawt_roster_any_waiting (agents)
         ? g_strdup ("true") : NULL;
}

/* How many of a team are working and how many are waiting, in words.  */
static char *
ask_roster_team (JsonObject *args)
{
  JsonArray *agents = ask_arr (args, "agents");
  const gchar *team = ask_str (args, "team");
  guint working = 0;
  guint waiting = 0;

  if (agents == NULL || team == NULL)
    return NULL;

  clawt_roster_team_tally (agents, team, &working, &waiting);
  return clawt_roster_team_text (working, waiting);
}

static char *
ask_team_remote (JsonObject *args)
{
  JsonObject *team = ask_obj (args, "team");

  return team != NULL ? clawt_team_remote_members_label (team) : NULL;
}

/* -- Agent settings with words of their own.  -- */

/* The switch that keeps an agent's own tools inside its computer.  */
static char *
ask_confine_tools (JsonObject *args)
{
  ASK_OBJECT (builder);

  (void) args;
  ask_put (builder, "label", clawt_agent_confine_tools_label ());
  ask_put (builder, "explanation", clawt_agent_confine_tools_explanation ());
  ask_put (builder, "badge", clawt_agent_confine_tools_badge ());
  ask_put (builder, "reset_note", clawt_agent_confine_tools_reset_note ());
  ASK_ANSWER (builder);
}

/* What `model.refused_drafts' set to NICK means under PROVIDER.  */
static char *
ask_refused_drafts (JsonObject *args)
{
  ClawtRefusedDrafts setting
    = clawt_refused_drafts_from_nick (ask_str (args, "nick"));
  ASK_OBJECT (builder);

  ask_put (builder, "title", clawt_refused_drafts_title ());
  ask_put (builder, "nick", clawt_refused_drafts_nick (setting));
  ask_put (builder, "label", clawt_refused_drafts_label (setting));
  ask_put (builder, "explanation",
           clawt_refused_drafts_explanation (setting));
  ask_put (builder, "notice",
           clawt_refused_drafts_notice (setting, ask_str (args, "provider")));
  ASK_ANSWER (builder);
}

/* What removing AGENT may delete besides it, or nothing when its kind of
   computer has nothing to delete.  */
static char *
ask_computer_delete (JsonObject *args)
{
  const gchar *nick = ask_str (args, "type");
  gint type = 0;

  if (nick == NULL
      || !clawt_enum_from_nick (CLAWT_TYPE_COMPUTER_TYPE, nick, &type))
    return NULL;

  return clawt_computer_type_delete_label ((ClawtComputerType) type,
                                           ask_str (args, "agent"));
}

/* -- Linked fleets: the lead, the details, the tasks handed over.  -- */

static char *
ask_fed_member (JsonObject *args)
{
  JsonObject *fleet = ask_obj (args, "fleet");
  JsonObject *agent = ask_obj (args, "agent");
  g_autofree gchar *details = NULL;

  if (agent == NULL)
    return NULL;

  details = clawt_fed_agent_details (fleet, agent);

  {
    ASK_OBJECT (builder);
    ask_put_bool (builder, "lead", clawt_fed_agent_is_lead (fleet, agent));
    ask_put (builder, "details", details);
    ASK_ANSWER (builder);
  }
}

static char *
ask_fed_tasks (JsonObject *args)
{
  JsonObject *fleet = ask_obj (args, "fleet");
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  g_autoptr (GPtrArray) tasks = NULL;
  guint i;

  if (fleet == NULL)
    return NULL;

  tasks = clawt_fed_fleet_tasks (fleet);
  json_builder_begin_array (builder);

  for (i = 0; tasks != NULL && i < tasks->len; i++)
    {
      JsonObject *task = g_ptr_array_index (tasks, i);
      g_autofree gchar *line = clawt_fed_task_line (task);

      json_builder_begin_object (builder);
      ask_put (builder, "id", ask_str (task, "id"));
      ask_put (builder, "line", line);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  return ask_finish (builder);
}

/* -- The Spend page's chart (clawt-usage-chart.h).  -- */

/* Everything the page draws from its two ledger replies.  */
static char *
ask_usage_chart (JsonObject *args)
{
  JsonObject *breakdown = ask_obj (args, "breakdown");
  g_autoptr (JsonNode) model = NULL;

  if (breakdown == NULL)
    return NULL;

  model = clawt_usage_chart_model (breakdown, ask_obj (args, "trend"),
                                   ask_obj (args, "colors"));
  return model != NULL ? cmacs_clawt_render_node_to_json (model) : NULL;
}

/* The `usage.ledger' payload for a PERIOD and a VIEW, both by nickname:
   the breakdown's, or with TREND the trend's.  PLAIN asks the trend by
   day alone, for a daemon too old to split a day.  An AGENT narrows the
   views that are about tags.  */
static char *
ask_usage_chart_payload (JsonObject *args)
{
  guint period = ask_str (args, "period") != NULL
    ? clawt_usage_chart_period_index (ask_str (args, "period"))
    : clawt_usage_chart_period_default ();
  guint view = clawt_usage_chart_view_index (ask_str (args, "view"));
  const gchar *by = clawt_usage_chart_view_by (view);
  const gchar *agent = ask_str (args, "agent");
  g_autoptr (JsonNode) payload = NULL;

  /* The two views of tags, as the GTK client's `view_takes_agent'.  */
  if (strstr (by, "tag") == NULL)
    agent = NULL;

  if (ask_bool (args, "trend"))
    by = ask_bool (args, "plain") ? "day"
         : clawt_usage_chart_view_trend_by (view);

  payload = clawt_usage_ledger_payload
    (clawt_usage_chart_period_since (period, ask_now_seconds (args)), by,
     agent);
  return payload != NULL ? cmacs_clawt_render_node_to_json (payload) : NULL;
}

static char *
ask_usage_chart_default (JsonObject *args)
{
  (void) args;
  return g_strdup (clawt_usage_chart_period_nth
                   (clawt_usage_chart_period_default ()));
}

/* -- An integration's form (clawt-integration-field.h).  -- */

static const char *
field_kind_name (ClawtFieldKind kind)
{
  switch (kind)
    {
    case CLAWT_FIELD_SECRET:  return "secret";
    case CLAWT_FIELD_INT:     return "int";
    case CLAWT_FIELD_BOOLEAN: return "boolean";
    case CLAWT_FIELD_CHOICE:  return "choice";
    case CLAWT_FIELD_LIST:    return "list";
    case CLAWT_FIELD_FLAGS:   return "flags";
    case CLAWT_FIELD_TEXT:
    default:                  return "text";
    }
}

static void
put_field (JsonBuilder *builder, const ClawtIntegrationField *field)
{
  gsize c;

  json_builder_begin_object (builder);
  ask_put (builder, "key", field->key);
  ask_put (builder, "label", field->label);
  ask_put (builder, "hint", field->hint);
  ask_put (builder, "example", field->example);
  ask_put (builder, "kind", field_kind_name (field->kind));
  ask_put (builder, "when_key", field->when_key);
  ask_put (builder, "when_value", field->when_value);
  ask_put (builder, "default", clawt_integration_field_default (field));
  ask_put_bool (builder, "required", field->required);
  ask_put_bool (builder, "on", field->kind == CLAWT_FIELD_BOOLEAN
                && clawt_integration_field_flag_default (field));
  json_builder_set_member_name (builder, "choices");
  json_builder_begin_array (builder);

  for (c = 0; field->choices != NULL && field->choices[c] != NULL; c++)
    {
      json_builder_begin_object (builder);
      ask_put (builder, "nick", field->choices[c]);
      ask_put (builder, "label", field->choice_labels != NULL
               ? field->choice_labels[c] : field->choices[c]);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  json_builder_end_object (builder);
}

/* The fields of an integration of TYPE, in the form's order.  */
static char *
ask_integration_fields (JsonObject *args)
{
  g_autoptr (JsonBuilder) builder = json_builder_new ();
  const gchar *type = ask_str (args, "type");
  const ClawtIntegrationField *fields;
  gsize n = 0;
  gsize i;

  if (type == NULL)
    return NULL;

  fields = clawt_integration_fields (type, &n);
  json_builder_begin_array (builder);

  for (i = 0; fields != NULL && i < n; i++)
    put_field (builder, &fields[i]);

  json_builder_end_array (builder);
  return ask_finish (builder);
}

static char *
ask_integration_needs (JsonObject *args)
{
  const gchar *type = ask_str (args, "type");

  return type != NULL ? clawt_integration_needs_summary (type) : NULL;
}

/* Write what somebody typed in FIELD's box into BUILDER, or into SECRETS
   for a secret, which has to wait for the others.  */
static gboolean
put_field_value (const ClawtIntegrationField *field, const gchar *text,
                 JsonBuilder *builder, JsonArray *secrets, GError **error)
{
  g_auto (GStrv) parts = NULL;
  gsize i;

  switch (field->kind)
    {
    case CLAWT_FIELD_INT:
      return clawt_integration_field_add_int (field, builder, text, error);

    case CLAWT_FIELD_SECRET:
      return clawt_integration_field_add_secret (field, secrets, text, error);

    case CLAWT_FIELD_BOOLEAN:
      json_builder_set_member_name (builder, field->key);
      json_builder_add_boolean_value (builder, g_str_equal (text, "true"));
      return TRUE;

    case CLAWT_FIELD_LIST:
    case CLAWT_FIELD_FLAGS:
      json_builder_set_member_name (builder, field->key);
      json_builder_begin_array (builder);
      parts = g_strsplit (text, ",", -1);

      for (i = 0; parts[i] != NULL; i++)
        if (*g_strstrip (parts[i]) != '\0')
          json_builder_add_string_value (builder, parts[i]);

      json_builder_end_array (builder);
      return TRUE;

    case CLAWT_FIELD_TEXT:
    case CLAWT_FIELD_CHOICE:
    default:
      json_builder_set_member_name (builder, field->key);
      json_builder_add_string_value (builder, text);
      return TRUE;
    }
}

/* The members of an `integration.add' or `.update' payload from VALUES,
   an object of field label -> what its box holds.  By label because one
   key can be two fields, each for another choice.  Answers `payload', or
   `error' with the library's reason and no payload at all.  */
static char *
ask_integration_payload (JsonObject *args)
{
  const gchar *type = ask_str (args, "type");
  JsonObject *values = ask_obj (args, "values");
  g_autoptr (JsonBuilder) members = json_builder_new ();
  g_autoptr (JsonArray) secrets = json_array_new ();
  g_autoptr (GError) error = NULL;
  const ClawtIntegrationField *fields;
  gsize n = 0;
  gsize i;

  if (type == NULL || values == NULL)
    return NULL;

  fields = clawt_integration_fields (type, &n);
  json_builder_begin_object (members);

  for (i = 0; fields != NULL && i < n && error == NULL; i++)
    {
      const gchar *text = ask_str (values, fields[i].label);

      if (text != NULL)
        put_field_value (&fields[i], text, members, secrets, &error);
    }

  clawt_integration_secrets_write (secrets, members);
  json_builder_end_object (members);

  {
    ASK_OBJECT (builder);

    if (error != NULL)
      ask_put (builder, "error", error->message);
    else
      ask_put_node (builder, "payload", json_builder_get_root (members));

    ASK_ANSWER (builder);
  }
}

/* Whether the decision ID is a device verification.  */
static char *
ask_verify_decision (JsonObject *args)
{
  return clawt_verify_decision_id_is_one (ask_str (args, "id"))
         ? g_strdup ("true") : NULL;
}

/* -- Files.  -- */

/* Whose exchange a file sent to a room goes in, from its members.  */
static char *
ask_attachment_room_agent (JsonObject *args)
{
  JsonArray *members = ask_arr (args, "members");

  return members != NULL ? clawt_attachment_room_agent (members) : NULL;
}

/* -- Point and Chat's settings (clawt-point-settings.h).  -- */

/* Every key of point.yaml with its words and its value, and what was
   wrong with the file.  */
static char *
ask_point_settings (JsonObject *args)
{
  g_autoptr (GError) error = NULL;
  g_autoptr (ClawtPointSettings) settings
    = clawt_point_settings_load (ask_str (args, "path"), &error);
  GPtrArray *problems;
  guint i;
  ASK_OBJECT (builder);

  if (settings == NULL)
    {
      ask_put (builder, "error", error != NULL ? error->message
                                               : "point.yaml was not read");
      ASK_ANSWER (builder);
    }

  json_builder_set_member_name (builder, "settings");
  json_builder_begin_array (builder);

  for (i = 0; i < clawt_point_setting_count (); i++)
    {
      const ClawtPointSettingInfo *info = clawt_point_setting_nth (i);
      g_autofree gchar *value = clawt_point_settings_get_text (settings,
                                                               info->key);
      gsize c;

      json_builder_begin_object (builder);
      ask_put (builder, "key", info->key);
      ask_put (builder, "title", info->title);
      ask_put (builder, "doc", info->doc);
      ask_put (builder, "value", value);
      ask_put (builder, "default", info->default_text);
      json_builder_set_member_name (builder, "choices");
      json_builder_begin_array (builder);

      for (c = 0; info->choices != NULL && info->choices[c] != NULL; c++)
        json_builder_add_string_value (builder, info->choices[c]);

      json_builder_end_array (builder);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  json_builder_set_member_name (builder, "problems");
  json_builder_begin_array (builder);
  problems = clawt_point_settings_get_problems (settings);

  for (i = 0; problems != NULL && i < problems->len; i++)
    json_builder_add_string_value (builder, g_ptr_array_index (problems, i));

  json_builder_end_array (builder);
  ASK_ANSWER (builder);
}

const CmacsClawtQuestion cmacs_clawt_view_questions[] = {
  { "mention",             ask_mention },
  { "draft",               ask_draft },
  { "merge-split",         ask_merge_split },
  { "exchange",            ask_exchange },
  { "fallbacks",           ask_fallbacks },
  { "network",             ask_network },
  { "face",                ask_face },
  { "face-shapes",         ask_face_shapes },
  { "face-random",         ask_face_random },
  { "face-next-blink",     ask_face_next_blink },
  { "ephemeral-badge",     ask_ephemeral_badge },
  { "team-tags-label",     ask_team_tags_label },
  { "team-tags",           ask_team_tags },
  { "usage-login",         ask_usage_login },
  { "container-detail",    ask_container_detail },
  { "container-pressure",  ask_container_pressure },
  { "container-oom",       ask_container_oom },
  { "container-limits",    ask_container_limits },
  { "change-note",         ask_change_note },
  { "office-roster",       ask_office_roster },
  { "broker-view",         ask_broker_view },
  { "fed-peer",            ask_fed_peer },
  { "fed-audit",           ask_fed_audit },
  { "fed-chips",           ask_fed_chips },
  { "fed-matches",         ask_fed_matches },
  { "fed-agent",           ask_fed_agent },
  { "fed-room",            ask_fed_room },
  { "fed-sender",          ask_fed_sender },
  { "fed-ref",             ask_fed_ref },
  { "fed-delivery",        ask_fed_delivery },
  { "fed-tiers",           ask_fed_tiers },
  { "fed-grant-fields",    ask_fed_grant_fields },
  { "session-lineage",     ask_session_lineage },
  { "reactions",           ask_reactions },
  { "emoji-complete",      ask_emoji_complete },
  { "emoji-expand",        ask_emoji_expand },
  { "emoji-key",           ask_emoji_key },
  { "rehearsal-summary",   ask_rehearsal_summary },
  { "rehearsal-report",    ask_rehearsal_report },
  { "diff-locate",         ask_diff_locate },
  { "why-text",            ask_why_text },
  { "roster-agent",          ask_roster_agent },
  { "roster-dots",           ask_roster_dots },
  { "roster-waiting",        ask_roster_waiting },
  { "roster-team",           ask_roster_team },
  { "team-remote",           ask_team_remote },
  { "confine-tools",         ask_confine_tools },
  { "refused-drafts",        ask_refused_drafts },
  { "computer-delete",       ask_computer_delete },
  { "fed-member",            ask_fed_member },
  { "fed-tasks",             ask_fed_tasks },
  { "usage-chart",           ask_usage_chart },
  { "usage-chart-payload",   ask_usage_chart_payload },
  { "usage-chart-default",   ask_usage_chart_default },
  { "integration-fields",    ask_integration_fields },
  { "integration-needs",     ask_integration_needs },
  { "integration-payload",   ask_integration_payload },
  { "attachment-room-agent", ask_attachment_room_agent },
  { "verify-decision",     ask_verify_decision },
  { "point-settings",        ask_point_settings },
  { NULL, NULL },
};

#endif /* HAVE_CMACS_CLAWTILLA */
