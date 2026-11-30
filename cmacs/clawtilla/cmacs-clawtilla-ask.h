/* Clawtilla fleet client for CMacs -- argument and answer helpers for the questions.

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

#ifndef CMACS_CLAWTILLA_ASK_H
#define CMACS_CLAWTILLA_ASK_H

/* Included by the translation units that answer questions
   (cmacs-clawtilla-render.c, -view.c, -models.c), all of which see
   <clawtilla.h> and never lisp.h.  Static inline, because a question is
   three lines and these are most of them.  */

#include <clawtilla.h>
#include <glib.h>
#include <json-glib/json-glib.h>

typedef char *(*CmacsClawtAskFn) (JsonObject *args);

/* One row of a table of questions.  */
typedef struct
{
  const char      *name;
  CmacsClawtAskFn  answer;
} CmacsClawtQuestion;

/* The tables of the other files; each ends with a NULL name.  */
extern const CmacsClawtQuestion cmacs_clawt_view_questions[];
extern const CmacsClawtQuestion cmacs_clawt_model_questions[];

static inline char *
cmacs_clawt_render_node_to_json (JsonNode *node)
{
  g_autoptr (JsonGenerator) generator = json_generator_new ();

  json_generator_set_root (generator, node);
  return json_generator_to_data (generator, NULL);
}

static inline JsonNode *
cmacs_clawt_render_parse (const char *json)
{
  g_autoptr (JsonParser) parser = json_parser_new ();
  JsonNode *root;

  if (json == NULL || !json_parser_load_from_data (parser, json, -1, NULL))
    return NULL;

  /* An empty document parses fine and leaves a NULL root, and
     json_node_copy() of that is a CRITICAL rather than NULL back.  */
  root = json_parser_get_root (parser);

  return root != NULL ? json_node_copy (root) : NULL;
}

static inline const gchar *
ask_str (JsonObject *args, const char *key)
{
  JsonNode *node = args != NULL ? json_object_get_member (args, key) : NULL;

  if (node == NULL || !JSON_NODE_HOLDS_VALUE (node)
      || json_node_get_value_type (node) != G_TYPE_STRING)
    return NULL;

  return json_node_get_string (node);
}

static inline gint64
ask_int (JsonObject *args, const char *key)
{
  JsonNode *node = args != NULL ? json_object_get_member (args, key) : NULL;

  if (node == NULL || !JSON_NODE_HOLDS_VALUE (node))
    return 0;

  /* Lisp sends a float for anything past a fixnum's JSON range, and a
     timestamp in microseconds is the one value here that might be.  */
  if (json_node_get_value_type (node) == G_TYPE_DOUBLE)
    return (gint64) json_node_get_double (node);

  if (json_node_get_value_type (node) != G_TYPE_INT64)
    return 0;

  return json_node_get_int (node);
}

static inline gboolean
ask_bool (JsonObject *args, const char *key)
{
  JsonNode *node = args != NULL ? json_object_get_member (args, key) : NULL;

  if (node == NULL || !JSON_NODE_HOLDS_VALUE (node)
      || json_node_get_value_type (node) != G_TYPE_BOOLEAN)
    return FALSE;

  return json_node_get_boolean (node);
}

static inline JsonObject *
ask_obj (JsonObject *args, const char *key)
{
  JsonNode *node = args != NULL ? json_object_get_member (args, key) : NULL;

  return (node != NULL && JSON_NODE_HOLDS_OBJECT (node))
         ? json_node_get_object (node) : NULL;
}

static inline JsonArray *
ask_arr (JsonObject *args, const char *key)
{
  JsonNode *node = args != NULL ? json_object_get_member (args, key) : NULL;

  return (node != NULL && JSON_NODE_HOLDS_ARRAY (node))
         ? json_node_get_array (node) : NULL;
}

static inline gint64
ask_now_seconds (JsonObject *args)
{
  gint64 now = ask_int (args, "now");

  return now > 0 ? now : g_get_real_time () / G_USEC_PER_SEC;
}

static inline char *
ask_number (gint64 value)
{
  return g_strdup_printf ("%" G_GINT64_FORMAT, value);
}

static inline char *
ask_finish (JsonBuilder *builder)
{
  g_autoptr (JsonNode) root = json_builder_get_root (builder);

  return cmacs_clawt_render_node_to_json (root);
}

static inline void
ask_put (JsonBuilder *builder, const char *name, const gchar *value)
{
  json_builder_set_member_name (builder, name);

  if (value != NULL)
    json_builder_add_string_value (builder, value);
  else
    json_builder_add_null_value (builder);
}

static inline void
ask_put_bool (JsonBuilder *builder, const char *name, gboolean value)
{
  json_builder_set_member_name (builder, name);
  json_builder_add_boolean_value (builder, value);
}


/* Put JSON node NODE (taken) under NAME, null when there is none.  */
static inline void
ask_put_node (JsonBuilder *builder, const char *name, JsonNode *node)
{
  json_builder_set_member_name (builder, name);

  if (node != NULL)
    json_builder_add_value (builder, node);
  else
    json_builder_add_null_value (builder);
}

static inline void
ask_put_int (JsonBuilder *builder, const char *name, gint64 value)
{
  json_builder_set_member_name (builder, name);
  json_builder_add_int_value (builder, value);
}

#endif /* CMACS_CLAWTILLA_ASK_H */
