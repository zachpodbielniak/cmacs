/* Clawtilla fleet client for CMacs -- questions answered by the board, schedule and condition models.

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

#include "clawt-lrg-board-model.h"
#include "clawt-lrg-condition-model.h"
#include "clawt-lrg-fleet-model.h"
#include "clawt-lrg-schedule-model.h"

/* -- Somebody waiting on their own background work.  -- */

static char *
ask_waiting (JsonObject *args)
{
  JsonObject *agent = ask_obj (args, "agent");

  return agent != NULL
         ? clawt_lrg_fleet_waiting_text (agent, ask_now_seconds (args)) : NULL;
}

/* -- The agent board.  -- */

static void
put_chips (JsonBuilder *builder, GPtrArray *chips)
{
  guint i;

  json_builder_set_member_name (builder, "chips");
  json_builder_begin_array (builder);

  for (i = 0; chips != NULL && i < chips->len; i++)
    {
      const ClawtLrgBoardChip *chip = g_ptr_array_index (chips, i);

      json_builder_begin_object (builder);
      ask_put (builder, "worker", chip->worker);
      ask_put (builder, "title", chip->title);
      ask_put (builder, "state", chip->state);
      ask_put (builder, "text", chip->text);
      ask_put (builder, "tone", clawt_lrg_board_state_tone (chip->state));
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
}

static void
put_card (JsonBuilder *builder, const ClawtLrgBoardCard *card)
{
  json_builder_begin_object (builder);
  ask_put (builder, "id", card->id);
  ask_put (builder, "title", card->title);
  ask_put (builder, "state", card->state);
  ask_put (builder, "tone", clawt_lrg_board_state_tone (card->state));
  ask_put (builder, "repo", card->repo);
  ask_put (builder, "note", card->note);
  ask_put (builder, "elapsed", card->elapsed_label);
  ask_put (builder, "cost", card->cost_label);
  ask_put (builder, "ticket", card->ticket_label);
  ask_put (builder, "ticket_url", card->ticket_url);
  ask_put (builder, "review_wait", card->review_wait_label);
  ask_put (builder, "review_for", card->review_for);
  ask_put (builder, "blocks", card->blocks_line);
  ask_put_bool (builder, "quiet", card->quiet);
  put_chips (builder, card->chips);
  json_builder_end_object (builder);
}

static void
put_header (JsonBuilder *builder, const ClawtLrgBoardHeader *header)
{
  json_builder_set_member_name (builder, "header");
  json_builder_begin_object (builder);
  ask_put (builder, "agent", header->agent);
  ask_put (builder, "name", header->name);
  ask_put (builder, "state", header->state);
  ask_put (builder, "team", header->team);
  ask_put (builder, "step", header->step_text);
  ask_put (builder, "current_id", header->current_id);
  ask_put (builder, "current", header->current_title);
  ask_put (builder, "activity", header->activity_label);
  ask_put (builder, "counts", header->counts_line);
  json_builder_end_object (builder);
}

static void
put_lanes (JsonBuilder *builder, GPtrArray *lanes)
{
  guint i;

  json_builder_set_member_name (builder, "lanes");
  json_builder_begin_array (builder);

  for (i = 0; lanes != NULL && i < lanes->len; i++)
    {
      const ClawtLrgBoardLane *lane = g_ptr_array_index (lanes, i);

      json_builder_begin_object (builder);
      ask_put (builder, "agent", lane->agent);
      ask_put (builder, "name", lane->name);
      ask_put (builder, "state", lane->state);
      ask_put (builder, "current_id", lane->current_id);
      ask_put (builder, "current", lane->current_title);
      ask_put (builder, "step", lane->step_text);
      ask_put (builder, "queue", lane->queue_label);
      ask_put (builder, "activity", lane->activity_label);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
}

static void
put_bars (JsonBuilder *builder, GPtrArray *bars, guint cells)
{
  guint i;

  json_builder_set_member_name (builder, "bars");
  json_builder_begin_array (builder);

  for (i = 0; bars != NULL && i < bars->len; i++)
    {
      const ClawtLrgBoardBar *bar = g_ptr_array_index (bars, i);
      g_autofree gchar *text
        = clawt_lrg_board_bar_cells (bar->x0, bar->x1, cells);

      json_builder_begin_object (builder);
      ask_put (builder, "task", bar->task_id);
      ask_put (builder, "label", bar->label);
      ask_put (builder, "state", bar->state);
      ask_put (builder, "tone", bar->tone);
      ask_put (builder, "cells", text);
      ask_put_int (builder, "depth", bar->depth);
      ask_put_int (builder, "from", bar->from);
      ask_put_int (builder, "to", bar->to);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
}

/* A `task.board' reply, parsed and worded.  With STEP (an object: kind,
   agent, tool, text, detail, failed, at) the step is first patched into
   it, the way a live turn moves a row without asking again.  */
static char *
ask_board (JsonObject *args)
{
  JsonObject *reply = ask_obj (args, "reply");
  JsonObject *step = ask_obj (args, "step");
  guint cells = (guint) CLAMP (ask_int (args, "cells"), 10, 400);
  g_autoptr (ClawtLrgBoard) board = NULL;
  guint i, c;
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  if (reply == NULL || (board = clawt_lrg_board_parse (reply)) == NULL)
    return NULL;

  if (step != NULL)
    {
      g_autofree gchar *line
        = clawt_lrg_board_step_line (ask_str (step, "kind"),
                                     ask_str (step, "agent"),
                                     ask_str (step, "tool"),
                                     ask_str (step, "text"),
                                     ask_str (step, "detail"),
                                     ask_bool (step, "failed"));

      clawt_lrg_board_patch_step (board, ask_str (step, "agent"), line,
                                  ask_int (step, "at"));
    }

  json_builder_begin_object (builder);
  ask_put (builder, "agent", board->agent);
  ask_put (builder, "team", board->team);
  ask_put (builder, "window", board->window_spec);
  ask_put_int (builder, "now", board->now);
  ask_put_int (builder, "axis_from", board->axis_from);
  ask_put_int (builder, "axis_to", board->axis_to);
  ask_put_int (builder, "now_cell",
               (gint64) (CLAMP (board->now_x, 0.0, 1.0) * cells));
  put_header (builder, &board->header);
  json_builder_set_member_name (builder, "columns");
  json_builder_begin_array (builder);

  for (c = 0; board->columns != NULL && c < board->columns->len; c++)
    {
      const ClawtLrgBoardColumn *column = g_ptr_array_index (board->columns, c);

      json_builder_begin_object (builder);
      ask_put (builder, "id", column->id);
      ask_put (builder, "label", column->label);
      ask_put_bool (builder, "collapsed", column->collapsed);
      json_builder_set_member_name (builder, "cards");
      json_builder_begin_array (builder);

      for (i = 0; column->cards != NULL && i < column->cards->len; i++)
        put_card (builder, g_ptr_array_index (column->cards, i));

      json_builder_end_array (builder);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  put_lanes (builder, board->lanes);
  put_bars (builder, board->bars, cells);
  json_builder_end_object (builder);
  return ask_finish (builder);
}

static char *
ask_board_views (JsonObject *args)
{
  guint i;
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  (void) args;
  json_builder_begin_array (builder);

  for (i = 0; i < clawt_lrg_board_view_count (); i++)
    json_builder_add_string_value
      (builder, clawt_lrg_board_view_label ((ClawtLrgBoardView) i));

  json_builder_end_array (builder);
  return ask_finish (builder);
}

/* What an event means to a board: "refresh", "step", or nothing.  */
static char *
ask_board_event (JsonObject *args)
{
  const gchar *kind = ask_str (args, "kind");

  if (kind == NULL)
    return NULL;

  if (clawt_lrg_board_event_is_step (kind))
    return g_strdup ("step");

  return clawt_lrg_board_event_refreshes (kind) ? g_strdup ("refresh") : NULL;
}

/* -- The schedule.  -- */

static ClawtLrgSchedView
ask_sched_view (JsonObject *args)
{
  gint64 view = ask_int (args, "view");
  gint64 last = (gint64) clawt_lrg_schedule_view_count () - 1;

  return (ClawtLrgSchedView) CLAMP (view, 0, last);
}

static char *
ask_schedule_views (JsonObject *args)
{
  guint i;
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  (void) args;
  json_builder_begin_array (builder);

  for (i = 0; i < clawt_lrg_schedule_view_count (); i++)
    json_builder_add_string_value
      (builder, clawt_lrg_schedule_view_label ((ClawtLrgSchedView) i));

  json_builder_end_array (builder);
  return ask_finish (builder);
}

/* The frame and payload for VIEW around a day, moved by DIRECTION.  With
   no day given, today in ZONE.  */
static char *
ask_schedule_request (JsonObject *args)
{
  ClawtLrgSchedView view = ask_sched_view (args);
  const gchar *zone = ask_str (args, "zone");
  gint64 direction = CLAMP (ask_int (args, "direction"), -1, 1);
  gint ty = 0, tm = 0, td = 0;
  gint y, m, d;
  g_autofree gchar *from = NULL;
  g_autofree gchar *to = NULL;
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  clawt_lrg_schedule_today (zone, &ty, &tm, &td);
  y = (gint) ask_int (args, "year");
  m = (gint) ask_int (args, "month");
  d = (gint) ask_int (args, "day");

  if (y < 1 || m < 1 || m > 12 || d < 1 || d > 31)
    y = ty, m = tm, d = td;

  if (direction != 0)
    clawt_lrg_schedule_move (view, (gint) direction, ty, tm, td, &y, &m, &d);

  json_builder_begin_object (builder);
  ask_put_int (builder, "year", y);
  ask_put_int (builder, "month", m);
  ask_put_int (builder, "day", d);
  ask_put_int (builder, "today_year", ty);
  ask_put_int (builder, "today_month", tm);
  ask_put_int (builder, "today_day", td);

  if (view == CLAWT_LRG_SCHED_UPCOMING)
    {
      ask_put (builder, "kind", "routine.upcoming");
      ask_put_node (builder, "payload",
                    clawt_lrg_schedule_upcoming_payload
                      (ask_str (args, "agent"), ask_str (args, "team")));
    }
  else
    {
      clawt_lrg_schedule_range (view, y, m, d, &from, &to);
      ask_put (builder, "kind", "routine.occurrences");
      ask_put (builder, "from", from);
      ask_put (builder, "to", to);
      ask_put_node (builder, "payload",
                    clawt_lrg_schedule_occurrences_payload
                      (from, to, ask_str (args, "agent"),
                       ask_str (args, "team"), ask_bool (args, "disabled"),
                       clawt_lrg_schedule_wants_collapse (view)));
    }

  json_builder_end_object (builder);
  return ask_finish (builder);
}

static void
put_sched_rows (JsonBuilder *builder, const char *name, GPtrArray *rows)
{
  guint i;

  json_builder_set_member_name (builder, name);
  json_builder_begin_array (builder);

  for (i = 0; rows != NULL && i < rows->len; i++)
    {
      const ClawtLrgSchedRow *row = g_ptr_array_index (rows, i);

      json_builder_begin_object (builder);
      ask_put (builder, "title", row->title);
      ask_put (builder, "agent", row->agent);
      ask_put (builder, "when", row->when);
      ask_put (builder, "day", row->day);
      ask_put (builder, "status", row->status);
      ask_put (builder, "status_label", row->status_label);
      ask_put (builder, "tone", row->tone);
      ask_put (builder, "source", row->source_note);
      ask_put (builder, "tooltip", row->tooltip);
      ask_put (builder, "task", row->task);
      ask_put (builder, "room", row->room);
      ask_put (builder, "routine", row->routine);
      ask_put (builder, "summary", row->summary);
      ask_put (builder, "counts", row->counts);
      ask_put_int (builder, "sort", row->sort_key);
      ask_put_int (builder, "count", row->count);
      ask_put_bool (builder, "group", row->group);
      put_sched_rows (builder, "children", row->children);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
}

static char *
ask_schedule (JsonObject *args)
{
  JsonNode *reply = args != NULL ? json_object_get_member (args, "reply") : NULL;
  g_autofree gchar *zone = NULL;
  g_autoptr (GPtrArray) rows = NULL;
  g_autoptr (GPtrArray) loose = NULL;
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  if (reply == NULL)
    return NULL;

  zone = clawt_lrg_schedule_zone_line (reply);
  rows = clawt_lrg_schedule_rows (reply);
  loose = clawt_lrg_schedule_unscheduled (reply);
  json_builder_begin_object (builder);
  ask_put (builder, "zone", zone);
  put_sched_rows (builder, "rows", rows);
  put_sched_rows (builder, "unscheduled", loose);
  json_builder_end_object (builder);
  return ask_finish (builder);
}

/* -- Conditional routines.

   The tree is edited statelessly: the buffer holds the JSON of the
   `when', sends it with an operation, and gets the new JSON and the
   rows to draw back.  Nothing here outlives one question, so there is
   no handle to leak and an abandoned buffer costs nothing.  -- */

/* The node at PATH, child indices joined by dots; "" is the root.  Sets
   *PARENT and *INDEX, NULL and 0 for the root.  */
static ClawtLrgCondNode *
condition_at (ClawtLrgCondNode *root, const gchar *path,
              ClawtLrgCondNode **parent, guint *index)
{
  ClawtLrgCondNode *node = root;
  g_auto (GStrv) steps = NULL;
  guint i;

  *parent = NULL;
  *index = 0;

  if (path == NULL || *path == '\0')
    return root;

  steps = g_strsplit (path, ".", -1);

  for (i = 0; steps[i] != NULL; i++)
    {
      guint64 n = 0;

      if (!g_ascii_string_to_unsigned (steps[i], 10, 0, G_MAXUINT, &n, NULL)
          || node->children == NULL || n >= node->children->len)
        return NULL;

      *parent = node;
      *index = (guint) n;
      node = g_ptr_array_index (node->children, (guint) n);
    }

  return node;
}

static const ClawtLrgCondField *
condition_field (const ClawtLrgCondNode *node, const gchar *name)
{
  guint n = 0;
  const ClawtLrgCondField *fields = clawt_lrg_condition_fields (node, &n);
  guint i;

  for (i = 0; name != NULL && i < n; i++)
    if (g_str_equal (fields[i].name, name))
      return &fields[i];

  return NULL;
}

static void
put_condition (JsonBuilder *builder, const ClawtLrgCondNode *node,
               const gchar *path, guint depth)
{
  static const char *const kinds[] = {
    "string", "text", "mono", "int", "number", "tristate", "lines", "days",
    "filter", "choice",
  };
  const gchar *const *ids = NULL;
  const gchar *const *labels = NULL;
  const gchar *label = node->shape;
  const ClawtLrgCondField *fields;
  guint n = 0;
  guint i;

  clawt_lrg_condition_shapes (&ids, &labels);

  for (i = 0; ids != NULL && ids[i] != NULL; i++)
    if (g_strcmp0 (ids[i], node->shape) == 0)
      label = labels[i];

  json_builder_begin_object (builder);
  ask_put (builder, "path", path);
  ask_put (builder, "shape", node->shape);
  ask_put (builder, "label", label);
  ask_put (builder, "error", node->error);
  ask_put_int (builder, "depth", depth);
  ask_put_int (builder, "for", node->for_n);
  ask_put_bool (builder, "group", clawt_lrg_condition_is_group (node));
  json_builder_set_member_name (builder, "fields");
  json_builder_begin_array (builder);
  fields = clawt_lrg_condition_fields (node, &n);

  for (i = 0; i < n; i++)
    {
      g_autofree gchar *text = clawt_lrg_condition_field_text (node, &fields[i]);

      json_builder_begin_object (builder);
      ask_put (builder, "name", fields[i].name);
      ask_put (builder, "label", fields[i].label);
      ask_put (builder, "kind",
               (guint) fields[i].kind < G_N_ELEMENTS (kinds)
               ? kinds[fields[i].kind] : "string");
      ask_put (builder, "choices", fields[i].choices);
      ask_put (builder, "hint", fields[i].hint);
      ask_put (builder, "text", text);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  json_builder_end_object (builder);

  for (i = 0; node->children != NULL && i < node->children->len; i++)
    {
      g_autofree gchar *child
        = *path == '\0' ? g_strdup_printf ("%u", i)
                        : g_strdup_printf ("%s.%u", path, i);

      put_condition (builder, g_ptr_array_index (node->children, i), child,
                     depth + 1);
    }
}

/* Apply OP to the tree.  Returns what was refused, or NULL.  */
static gchar *
condition_apply (ClawtLrgCondNode **root, const gchar *op, JsonObject *args)
{
  ClawtLrgCondNode *parent = NULL;
  guint index = 0;
  ClawtLrgCondNode *node
    = condition_at (*root, ask_str (args, "path"), &parent, &index);
  g_autoptr (GError) error = NULL;

  if (op == NULL)
    return NULL;

  if (node == NULL)
    return g_strdup ("That row is gone.");

  if (g_str_equal (op, "add"))
    {
      if (clawt_lrg_condition_add_leaf (node) == NULL)
        return g_strdup ("That row holds no more checks.");
    }
  else if (g_str_equal (op, "alongside"))
    clawt_lrg_condition_add_alongside (root);
  else if (g_str_equal (op, "remove"))
    {
      if (parent == NULL)
        return g_strdup ("The whole condition cannot be removed.");

      clawt_lrg_condition_remove_child (parent, index);
    }
  else if (g_str_equal (op, "not"))
    {
      if (parent != NULL)
        clawt_lrg_condition_toggle_child (parent, index);
      else
        clawt_lrg_condition_toggle_not (root);
    }
  else if (g_str_equal (op, "shape"))
    {
      if (ask_str (args, "shape") != NULL)
        clawt_lrg_condition_set_shape (node, ask_str (args, "shape"));
    }
  else if (g_str_equal (op, "for"))
    node->for_n = (gint) CLAMP (ask_int (args, "for"), 1, 100000);
  else if (g_str_equal (op, "field"))
    {
      const ClawtLrgCondField *field
        = condition_field (node, ask_str (args, "field"));

      if (field == NULL)
        return g_strdup ("That check has no such field.");

      if (!clawt_lrg_condition_field_set (node, field, ask_str (args, "text"),
                                          &error))
        return g_strdup (error != NULL ? error->message : "Not a value.");
    }
  else
    return g_strdup_printf ("Unknown operation %s.", op);

  return NULL;
}

static char *
ask_condition (JsonObject *args)
{
  JsonNode *when = args != NULL ? json_object_get_member (args, "when") : NULL;
  g_autoptr (ClawtLrgCondNode) root = clawt_lrg_condition_from_json (when);
  g_autofree gchar *refused = condition_apply (&root, ask_str (args, "op"),
                                               args);
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  clawt_lrg_condition_assign_paths (root);
  clawt_lrg_condition_apply_error (root, ask_str (args, "message"));
  json_builder_begin_object (builder);
  ask_put (builder, "refused", refused);
  ask_put_node (builder, "when", clawt_lrg_condition_to_json (root));
  json_builder_set_member_name (builder, "rows");
  json_builder_begin_array (builder);
  put_condition (builder, root, "", 0);
  json_builder_end_array (builder);
  json_builder_end_object (builder);
  return ask_finish (builder);
}

static char *
ask_condition_shapes (JsonObject *args)
{
  const gchar *const *ids = NULL;
  const gchar *const *labels = NULL;
  guint i;
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  (void) args;
  clawt_lrg_condition_shapes (&ids, &labels);
  json_builder_begin_array (builder);

  for (i = 0; ids != NULL && ids[i] != NULL; i++)
    {
      json_builder_begin_object (builder);
      ask_put (builder, "nick", ids[i]);
      ask_put (builder, "label", labels[i]);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  return ask_finish (builder);
}

/* The `routine.add' or `routine.update' payload for a form, or why not.
   FORM's members are ClawtLrgCondForm's; a number left out is -1, which
   is what the model calls unset.  */
static char *
ask_condition_payload (JsonObject *args)
{
  JsonObject *form = ask_obj (args, "form");
  JsonNode *when = args != NULL ? json_object_get_member (args, "when") : NULL;
  g_autoptr (ClawtLrgCondNode) root = clawt_lrg_condition_from_json (when);
  g_autoptr (GError) error = NULL;
  ClawtLrgCondForm f;
  JsonNode *payload;
  g_autofree gchar *yaml = NULL;
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  if (form == NULL)
    return NULL;

  memset (&f, 0, sizeof f);
  f.creating = ask_bool (form, "creating");
  f.id = ask_str (form, "id");
  f.description = ask_str (form, "description");
  f.instructions = ask_str (form, "instructions");
  f.agent = ask_str (form, "agent");
  f.directory = ask_str (form, "directory");
  f.model = ask_str (form, "model");
  f.schedule = ask_str (form, "schedule");
  f.at = ask_str (form, "at");
  f.weekday = ask_str (form, "weekday");
  f.cron = ask_str (form, "cron");
  f.every = ask_str (form, "every");
  f.fire = ask_str (form, "fire");
  f.cooldown = ask_str (form, "cooldown");
  f.expires = ask_str (form, "expires");
  f.jitter = ask_str (form, "jitter");
  f.worktree = ask_bool (form, "worktree");
  f.enabled = ask_bool (form, "enabled");
  f.catch_up = ask_bool (form, "catch_up");
  f.read_only = ask_bool (form, "read_only");
  f.proactive = ask_bool (form, "proactive");
  f.locked = ask_bool (form, "locked");
  f.once = ask_bool (form, "once");
  f.max_failures = json_object_has_member (form, "max_failures")
                   ? ask_int (form, "max_failures") : -1;
  f.max_runs = json_object_has_member (form, "max_runs")
               ? ask_int (form, "max_runs") : -1;
  f.error_limit = json_object_has_member (form, "error_limit")
                  ? ask_int (form, "error_limit") : -1;
  f.when = root;
  clawt_lrg_condition_assign_paths (root);
  payload = clawt_lrg_condition_payload (&f, &error);

  if (payload != NULL && JSON_NODE_HOLDS_OBJECT (payload))
    yaml = clawt_lrg_condition_document_to_yaml (json_node_get_object (payload),
                                                 NULL);

  json_builder_begin_object (builder);
  ask_put (builder, "error", error != NULL ? error->message : NULL);
  ask_put (builder, "yaml", yaml);
  ask_put_node (builder, "payload", payload);
  json_builder_end_object (builder);
  return ask_finish (builder);
}

static char *
ask_condition_from_yaml (JsonObject *args)
{
  g_autoptr (GError) error = NULL;
  const gchar *yaml = ask_str (args, "yaml");
  JsonNode *document;
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  document = clawt_lrg_condition_document_from_yaml (yaml != NULL ? yaml : "",
                                                     &error);
  json_builder_begin_object (builder);
  ask_put (builder, "error", error != NULL ? error->message : NULL);
  ask_put_node (builder, "document", document);
  json_builder_end_object (builder);
  return ask_finish (builder);
}

static char *
ask_condition_is (JsonObject *args)
{
  JsonObject *routine = ask_obj (args, "routine");

  return routine != NULL && clawt_lrg_condition_is_conditional (routine)
         ? g_strdup ("t") : NULL;
}

/* A `routine.history' reply or a `routine.test' one, in words.  */
static char *
ask_condition_history (JsonObject *args)
{
  JsonNode *reply = args != NULL ? json_object_get_member (args, "reply") : NULL;
  g_autofree gchar *line = NULL;
  g_autofree gchar *lines = NULL;
  g_autoptr (GPtrArray) marks = NULL;
  guint i;
  g_autoptr (JsonBuilder) builder = json_builder_new ();

  if (reply == NULL)
    return NULL;

  line = clawt_lrg_condition_list_line (reply);
  lines = clawt_lrg_condition_history_lines (reply);
  marks = clawt_lrg_condition_marks (reply, ask_str (args, "zone"),
                                     ask_str (args, "routine"));
  json_builder_begin_object (builder);
  ask_put (builder, "line", line);
  ask_put (builder, "lines", lines);
  json_builder_set_member_name (builder, "marks");
  json_builder_begin_array (builder);

  for (i = 0; marks != NULL && i < marks->len; i++)
    {
      const ClawtLrgCondMark *mark = g_ptr_array_index (marks, i);

      json_builder_begin_object (builder);
      ask_put (builder, "routine", mark->routine);
      ask_put (builder, "day", mark->day);
      ask_put (builder, "label", mark->label);
      ask_put (builder, "result", mark->result);
      ask_put_bool (builder, "fired", mark->fired);
      json_builder_end_object (builder);
    }

  json_builder_end_array (builder);
  json_builder_end_object (builder);
  return ask_finish (builder);
}

static char *
ask_condition_test (JsonObject *args)
{
  JsonNode *reply = args != NULL ? json_object_get_member (args, "reply") : NULL;

  return reply != NULL ? clawt_lrg_condition_test_lines (reply) : NULL;
}

const CmacsClawtQuestion cmacs_clawt_model_questions[] = {
  { "waiting",             ask_waiting },
  { "board",               ask_board },
  { "board-views",         ask_board_views },
  { "board-event",         ask_board_event },
  { "schedule-views",      ask_schedule_views },
  { "schedule-request",    ask_schedule_request },
  { "schedule",            ask_schedule },
  { "condition",           ask_condition },
  { "condition-shapes",    ask_condition_shapes },
  { "condition-payload",   ask_condition_payload },
  { "condition-from-yaml", ask_condition_from_yaml },
  { "condition-p",         ask_condition_is },
  { "condition-history",   ask_condition_history },
  { "condition-test",      ask_condition_test },
  { NULL, NULL },
};

#endif /* HAVE_CMACS_CLAWTILLA */
