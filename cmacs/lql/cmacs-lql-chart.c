/* cmacs-lql-chart.c --- drawing LQL charts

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

SPDX-License-Identifier: AGPL-3.0-or-later

   liblql attaches a chart *specification* to a table and draws nothing;
   the drawing -- characters and SVG -- is in liblql-tools, from a model
   this file builds.  A chart here is an integer naming a table and the
   specification to draw of it.  It outlives the query on purpose: the
   grid it belongs to is resized, re-themed and redrawn as another kind
   long after the run, and none of those may need the query again.

   Everything here runs on the Lisp thread and takes no environment lock,
   so a chart redraws while a query runs.  A kept table is never written
   to again; liblql's refcounts are atomic, which is all that its rows
   being shared with a source's snapshot asks for.

   Building a model cannot be cancelled and answers to no budget, so the
   size is checked first: a kind that draws one mark per row refuses more
   rows than MAX_POINTS, one that summarises them (a histogram, a
   heatmap, boxes) ten times as many.  */

#include <config.h>

#ifdef HAVE_CMACS_LQL

#include "cmacs-lql.h"
#include "cmacs-lql-engine.h"

#include <math.h>
#include <string.h>
#include <chart/lql-chart-model.h>
#include <chart/lql-chart-svg.h>
#include <chart/lql-chart-text.h>

#if defined HAVE_RSVG && defined USE_CAIRO
# include <librsvg/rsvg.h>
# include <cairo.h>
#endif

typedef struct
{
  LqlTable *table;
  LqlChart *chart;
} Entry;

/* id -> Entry.  Lisp thread only.  */
static GHashTable *charts;
static guint next_chart = 1;

static void
entry_free (gpointer data)
{
  Entry *e = data;

  g_clear_pointer (&e->table, lql_table_unref);
  g_clear_pointer (&e->chart, lql_chart_unref);
  g_free (e);
}

static guint
entry_add (LqlTable *table, LqlChart *chart)
{
  Entry *e = g_new0 (Entry, 1);
  guint id = next_chart++;

  e->table = lql_table_ref (table);
  e->chart = lql_chart_ref (chart);
  if (charts == NULL)
    charts = g_hash_table_new_full (g_direct_hash, g_direct_equal,
                                    NULL, entry_free);
  g_hash_table_insert (charts, GUINT_TO_POINTER (id), e);
  return id;
}

static Entry *
entry_get (guint id, GError **error)
{
  Entry *e = charts != NULL
    ? g_hash_table_lookup (charts, GUINT_TO_POINTER (id)) : NULL;

  if (e == NULL)
    g_set_error (error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND,
                 "chart %u is gone; run the query again", id);
  return e;
}

/* ── Specifications ─────────────────────────────────────────────── */

static const gchar *
rec_string (LqlRecord *rec, const gchar *key)
{
  LqlValue *v = lql_record_get (rec, key);

  return (v != NULL && lql_value_get_value_type (v) == LQL_VALUE_TYPE_STRING)
    ? lql_value_get_string (v) : NULL;
}

static gdouble
rec_number (LqlRecord *rec, const gchar *key, gdouble dflt)
{
  LqlValue *v = lql_record_get (rec, key);
  gdouble d;

  return (v != NULL && lql_value_get_number (v, &d)) ? d : dflt;
}

static GPtrArray *
rec_array (LqlRecord *rec, const gchar *key)
{
  LqlValue *v = lql_record_get (rec, key);

  return (v != NULL && lql_value_get_value_type (v) == LQL_VALUE_TYPE_ARRAY)
    ? lql_value_get_array (v) : NULL;
}

/* The chart SPEC_JSON describes, over TABLE: what it leaves out is
   inferred, the kind too when it gives none.  BASE, when given, is the
   chart the specification changes.  */
static LqlChart *
chart_from_spec (const gchar *spec_json, LqlTable *table,
                 const LqlChart *base, GError **error)
{
  g_autoptr (LqlValue) spec = NULL;
  g_autoptr (LqlChart) chart = NULL;
  LqlRecord *rec = NULL;
  LqlChartKind kind = LQL_CHART_LINE;
  const gchar *s;
  GPtrArray *items;
  gboolean infer_kind = TRUE;
  guint i;

  if (spec_json != NULL)
    {
      spec = lql_json_parse (spec_json, -1, error);
      if (spec == NULL)
        return NULL;
      if (lql_value_get_value_type (spec) == LQL_VALUE_TYPE_RECORD)
        rec = lql_value_get_record (spec);
    }
  if (base != NULL)
    {
      chart = lql_chart_copy (base);
      infer_kind = FALSE;
    }
  else
    chart = lql_chart_new (kind);
  if (rec != NULL)
    {
      s = rec_string (rec, "kind");
      if (s != NULL)
        {
          if (!lql_chart_kind_from_string (s, &kind))
            {
              g_set_error (error, G_IO_ERROR, G_IO_ERROR_INVALID_ARGUMENT,
                           "there is no chart kind \"%s\"", s);
              return NULL;
            }
          lql_chart_set_kind (chart, kind);
          infer_kind = FALSE;
        }
      /* An empty string takes a field back to "not given".  */
#define FIELD(KEY, SET)                                         \
      do                                                        \
        {                                                       \
          s = rec_string (rec, KEY);                            \
          if (s != NULL)                                        \
            SET (chart, *s != '\0' ? s : NULL);                 \
        }                                                       \
      while (0)
      FIELD ("x", lql_chart_set_x);
      FIELD ("by", lql_chart_set_by);
      FIELD ("title", lql_chart_set_title);
      FIELD ("x_label", lql_chart_set_x_label);
      FIELD ("y_label", lql_chart_set_y_label);
      FIELD ("mark", lql_chart_set_mark);
      FIELD ("facet", lql_chart_set_facet);
      FIELD ("theme", lql_chart_set_theme);
      FIELD ("kind_field", lql_chart_set_kind_field);
      FIELD ("vline_field", lql_chart_set_vline_field);
#undef FIELD
      items = rec_array (rec, "y");
      if (items != NULL)
        {
          g_autoptr (GPtrArray) names = g_ptr_array_new ();

          for (i = 0; i < items->len; i++)
            {
              LqlValue *v = g_ptr_array_index (items, i);

              if (lql_value_get_value_type (v) == LQL_VALUE_TYPE_STRING)
                g_ptr_array_add (names, (gpointer) lql_value_get_string (v));
            }
          g_ptr_array_add (names, NULL);
          lql_chart_set_y (chart, names->len > 1
                           ? (const gchar *const *) names->pdata : NULL);
        }
      items = rec_array (rec, "band");
      if (items != NULL && items->len >= 2)
        {
          LqlValue *lo = g_ptr_array_index (items, 0);
          LqlValue *hi = g_ptr_array_index (items, 1);

          if (lql_value_get_value_type (lo) == LQL_VALUE_TYPE_STRING
              && lql_value_get_value_type (hi) == LQL_VALUE_TYPE_STRING)
            lql_chart_set_band (chart, lql_value_get_string (lo),
                                lql_value_get_string (hi));
        }
      else if (items != NULL)
        lql_chart_set_band (chart, NULL, NULL);
      if (lql_record_has (rec, "log_y"))
        lql_chart_set_log_y (chart, rec_number (rec, "log_y", 0) != 0);
      if (lql_record_has (rec, "bins"))
        lql_chart_set_bins (chart, (guint) CLAMP (rec_number (rec, "bins", 0),
                                                  0, 10000));
      if (lql_record_has (rec, "y_min") || lql_record_has (rec, "y_max"))
        lql_chart_set_y_range (chart, rec_number (rec, "y_min", NAN),
                               rec_number (rec, "y_max", NAN));
      items = rec_array (rec, "hlines");
      for (i = 0; items != NULL && i < items->len; i++)
        {
          LqlValue *v = g_ptr_array_index (items, i);
          gdouble d;

          if (lql_value_get_value_type (v) == LQL_VALUE_TYPE_RECORD)
            lql_chart_add_hline (chart,
                                 rec_number (lql_value_get_record (v),
                                             "value", 0),
                                 rec_string (lql_value_get_record (v),
                                             "label"));
          else if (lql_value_get_number (v, &d))
            lql_chart_add_hline (chart, d, NULL);
        }
    }
  lql_chart_infer (chart, table, infer_kind);
  return g_steal_pointer (&chart);
}

/* ── Keeping ────────────────────────────────────────────────────── */

/**
 * cmacs_lql_chart_keep:
 * @table: a query's result
 *
 * Keep @table, and the chart the query gave it, under a new id.  A table
 * with no chart gets an inferred one.
 *
 * Returns: the id; 0 never is one.
 */
guint
cmacs_lql_chart_keep (LqlTable *table)
{
  LqlChart *own = lql_table_get_chart (table);
  g_autoptr (LqlChart) chart = NULL;

  if (own != NULL)
    return entry_add (table, own);
  chart = chart_from_spec (NULL, table, NULL, NULL);
  return entry_add (table, chart);
}

/**
 * cmacs_lql_chart_new:
 * @columns_json: the columns, as for an Elisp source
 * @rows_json: the rows, a JSON array of objects
 * @spec_json: (nullable): what to draw; inferred when %NULL
 * @error: return location for a #GError
 *
 * Make a chart of rows no query produced.
 *
 * Returns: its id, or 0.
 */
guint
cmacs_lql_chart_new (const gchar *columns_json, const gchar *rows_json,
                     const gchar *spec_json, GError **error)
{
  g_autoptr (LqlTable) table = NULL;
  g_autoptr (LqlValue) rows = NULL;
  g_autoptr (LqlChart) chart = NULL;
  GPtrArray *items;
  guint i, c;

  table = cmacs_lql_table_from_columns (columns_json, error);
  if (table == NULL)
    return 0;
  rows = lql_json_parse (rows_json, -1, error);
  if (rows == NULL)
    return 0;
  if (lql_value_get_value_type (rows) != LQL_VALUE_TYPE_ARRAY)
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_INVALID_DATA,
                   "a chart's rows must be a JSON array");
      return 0;
    }
  items = lql_value_get_array (rows);
  for (i = 0; items != NULL && i < items->len; i++)
    {
      LqlValue *item = g_ptr_array_index (items, i);
      g_autoptr (LqlRecord) out = NULL;

      if (lql_value_get_value_type (item) != LQL_VALUE_TYPE_RECORD)
        continue;
      out = lql_record_new ();
      for (c = 0; c < lql_table_get_n_columns (table); c++)
        {
          LqlColumn *col = lql_table_get_column (table, c);
          const gchar *name = lql_column_get_name (col);
          LqlValue *v = lql_record_get (lql_value_get_record (item), name);

          lql_record_take (out, name, v != NULL
                           ? cmacs_lql_coerce_value
                               (v, lql_column_get_column_type (col))
                           : lql_value_new_null ());
        }
      lql_table_take_row (table, g_steal_pointer (&out));
    }
  chart = chart_from_spec (spec_json, table, NULL, error);
  return chart != NULL ? entry_add (table, chart) : 0;
}

/**
 * cmacs_lql_chart_respec:
 * @id: a chart
 * @spec_json: what to draw differently
 * @error: return location for a #GError
 *
 * Make a second chart of @id's table.  @id keeps drawing what it drew.
 *
 * Returns: the new chart's id, or 0.
 */
guint
cmacs_lql_chart_respec (guint id, const gchar *spec_json, GError **error)
{
  Entry *e = entry_get (id, error);
  g_autoptr (LqlChart) chart = NULL;

  if (e == NULL)
    return 0;
  chart = chart_from_spec (spec_json, e->table, e->chart, error);
  return chart != NULL ? entry_add (e->table, chart) : 0;
}

void
cmacs_lql_chart_free (guint id)
{
  if (charts != NULL)
    g_hash_table_remove (charts, GUINT_TO_POINTER (id));
}

guint
cmacs_lql_chart_count (void)
{
  return charts != NULL ? g_hash_table_size (charts) : 0;
}

/**
 * cmacs_lql_chart_themes:
 *
 * Returns: (transfer full): the names of liblql's chart themes.
 */
gchar **
cmacs_lql_chart_themes (void)
{
  return lql_chart_theme_list ();
}

static void
append_field (GString *out, const gchar *key, const gchar *value)
{
  g_string_append_printf (out, ",\"%s\":", key);
  if (value != NULL)
    cmacs_lql_json_append_string (out, value);
  else
    g_string_append (out, "null");
}

/**
 * cmacs_lql_chart_describe:
 * @id: a chart
 * @error: return location for a #GError
 *
 * Returns: (transfer full): what @id draws, as JSON: the specification's
 *   keys, "rows" and "columns" ([{name,type}]).
 */
gchar *
cmacs_lql_chart_describe (guint id, GError **error)
{
  Entry *e = entry_get (id, error);
  const gchar *const *y;
  GString *out;
  guint i;

  if (e == NULL)
    return NULL;
  out = g_string_new ("{\"kind\":");
  cmacs_lql_json_append_string
    (out, lql_chart_kind_to_string (lql_chart_get_kind (e->chart)));
  append_field (out, "x", lql_chart_get_x (e->chart));
  append_field (out, "by", lql_chart_get_by (e->chart));
  append_field (out, "title", lql_chart_get_title (e->chart));
  append_field (out, "x_label", lql_chart_get_x_label (e->chart));
  append_field (out, "y_label", lql_chart_get_y_label (e->chart));
  append_field (out, "mark", lql_chart_get_mark (e->chart));
  append_field (out, "facet", lql_chart_get_facet (e->chart));
  append_field (out, "theme", lql_chart_get_theme (e->chart));
  g_string_append (out, ",\"y\":[");
  y = lql_chart_get_y (e->chart);
  for (i = 0; y != NULL && y[i] != NULL; i++)
    {
      if (i > 0)
        g_string_append_c (out, ',');
      cmacs_lql_json_append_string (out, y[i]);
    }
  g_string_append (out, "]");
  if (lql_chart_get_band_lower (e->chart) != NULL
      && lql_chart_get_band_upper (e->chart) != NULL)
    {
      g_string_append (out, ",\"band\":[");
      cmacs_lql_json_append_string (out, lql_chart_get_band_lower (e->chart));
      g_string_append_c (out, ',');
      cmacs_lql_json_append_string (out, lql_chart_get_band_upper (e->chart));
      g_string_append_c (out, ']');
    }
  g_string_append_printf (out, ",\"log_y\":%s,\"rows\":%u,\"columns\":[",
                          lql_chart_get_log_y (e->chart) ? "true" : "false",
                          lql_table_get_n_rows (e->table));
  for (i = 0; i < lql_table_get_n_columns (e->table); i++)
    {
      LqlColumn *col = lql_table_get_column (e->table, i);

      g_string_append (out, i > 0 ? ",{\"name\":" : "{\"name\":");
      cmacs_lql_json_append_string (out, lql_column_get_name (col));
      g_string_append (out, ",\"type\":");
      cmacs_lql_json_append_string (out, lql_value_type_to_string
                                      (lql_column_get_column_type (col)));
      g_string_append_c (out, '}');
    }
  g_string_append (out, "]}");
  return g_string_free (out, FALSE);
}

/* ── Drawing ────────────────────────────────────────────────────── */

/* The most cells a heatmap may have.  The model makes one for every x
   with every by:, seen together or not.  */
#define MAX_HEATMAP_CELLS 250000

/* Distinct values of FIELD in TABLE, as text; stops counting past MOST.  */
static guint
count_distinct (LqlTable *table, const gchar *field, guint most)
{
  g_autoptr (GHashTable) seen = NULL;
  guint r, n = lql_table_get_n_rows (table);

  if (field == NULL)
    return 1;
  seen = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, NULL);
  for (r = 0; r < n && g_hash_table_size (seen) <= most; r++)
    {
      LqlValue *v = lql_record_get (lql_table_get_row (table, r), field);

      g_hash_table_add (seen, v != NULL ? lql_value_to_string (v)
                                        : g_strdup (""));
    }
  return MAX (g_hash_table_size (seen), 1u);
}

/* Whether TABLE as CHART is a heatmap with more cells than can be made.
   Asked before the model is: it makes them all, in memory, at once.  */
static gboolean
too_many_cells (LqlTable *table, LqlChart *chart)
{
  guint64 columns, rows;

  if (lql_chart_get_kind (chart) != LQL_CHART_HEATMAP)
    return FALSE;
  columns = lql_chart_get_x (chart) != NULL
    ? count_distinct (table, lql_chart_get_x (chart), MAX_HEATMAP_CELLS)
    : lql_table_get_n_rows (table);
  rows = count_distinct (table, lql_chart_get_by (chart), MAX_HEATMAP_CELLS);
  return columns * rows > MAX_HEATMAP_CELLS;
}

static LqlChartModel *
model_of (guint id, const CmacsLqlDraw *draw, GError **error)
{
  Entry *e = entry_get (id, error);
  guint n, limit;

  if (e == NULL)
    return NULL;
  n = lql_table_get_n_rows (e->table);
  limit = draw->max_points;
  switch (lql_chart_get_kind (e->chart))
    {
    case LQL_CHART_HISTOGRAM:
    case LQL_CHART_HEATMAP:
    case LQL_CHART_BOX:
    case LQL_CHART_DENSITY:
      limit = limit > G_MAXUINT / 10 ? G_MAXUINT : limit * 10;
      break;
    case LQL_CHART_LINE:
    case LQL_CHART_AREA:
    case LQL_CHART_BAR:
    case LQL_CHART_STACKED_BAR:
    case LQL_CHART_HBAR:
    case LQL_CHART_SCATTER:
    case LQL_CHART_SPARKLINE:
    case LQL_CHART_QQ:
    case LQL_CHART_ERRORBAR:
    case LQL_CHART_RESIDUAL:
    case LQL_CHART_ROC:
    case LQL_CHART_SCREE:
    case LQL_CHART_SURVIVAL:
    case LQL_CHART_FOREST:
      break;
    }
  if (limit > 0 && n > limit)
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_NO_SPACE,
                   "%u rows are too many marks to draw (at most %u): "
                   "summarize them first, e.g. by bin(time, 1h)", n, limit);
      return NULL;
    }
  if (too_many_cells (e->table, e->chart))
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_NO_SPACE,
                   "that heatmap has too many cells to draw (at most %d): "
                   "put x and by: in bins, or summarize them",
                   MAX_HEATMAP_CELLS);
      return NULL;
    }
  return lql_chart_model_new (e->table, e->chart, error);
}

/* The theme to draw MODEL in: the query's own, else the one asked for.
   NULL is "auto".  *OWNED is what the caller unrefs.  */
static const LqlChartTheme *
theme_of (const LqlChartModel *model, const CmacsLqlDraw *draw,
          LqlChartTheme **owned)
{
  const LqlChartTheme *theme;

  *owned = NULL;
  theme = lql_chart_model_theme (model, draw->theme);
  if (theme == NULL && draw->have_colours)
    *owned = lql_chart_theme_new ("emacs", draw->dark, draw->colours[0],
                                  draw->colours[1], draw->colours[2],
                                  draw->colours[3], draw->colours + 4);
  return theme != NULL ? theme : *owned;
}

void
cmacs_lql_drawing_clear (CmacsLqlDrawing *drawing)
{
  g_clear_pointer (&drawing->text, g_free);
  g_clear_pointer (&drawing->map, g_free);
}

/**
 * cmacs_lql_chart_svg:
 * @id: a chart
 * @draw: how to draw it
 * @out: (out caller-allocates): the SVG document, and its hits as JSON
 *   arrays [shape, x, y, width, height, row, label], shape 0 a point
 * @error: return location for a #GError
 *
 * Returns: %TRUE when there was something to draw.
 */
gboolean
cmacs_lql_chart_svg (guint id, const CmacsLqlDraw *draw,
                     CmacsLqlDrawing *out, GError **error)
{
  g_autoptr (LqlChartModel) model = model_of (id, draw, error);
  g_autoptr (LqlChartTheme) owned = NULL;
  g_autoptr (GArray) hits = NULL;
  GString *map;
  guint i;

  memset (out, 0, sizeof *out);
  if (model == NULL)
    return FALSE;
  out->text = lql_chart_svg_render_hits (model, draw->width, draw->height,
                                         FALSE,
                                         theme_of (model, draw, &owned),
                                         &hits, &out->width, &out->height);
  if (out->text == NULL)
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_FAILED,
                   "the chart could not be drawn");
      return FALSE;
    }
  map = g_string_new ("[");
  if (hits != NULL && (draw->max_hits == 0 || hits->len <= draw->max_hits))
    for (i = 0; i < hits->len; i++)
      {
        const LqlChartHit *h = &g_array_index (hits, LqlChartHit, i);

        g_string_append_printf (map, "%s[%d,%d,%d,%d,%d,%d,",
                                i > 0 ? "," : "",
                                h->shape == LQL_CHART_HIT_RECT ? 1 : 0,
                                (gint) lrint (h->x), (gint) lrint (h->y),
                                (gint) lrint (h->width),
                                (gint) lrint (h->height), h->row);
        cmacs_lql_json_append_string (map, h->label);
        g_string_append_c (map, ']');
      }
  g_string_append_c (map, ']');
  out->map = g_string_free (map, FALSE);
  return TRUE;
}

/**
 * cmacs_lql_chart_text:
 * @id: a chart
 * @draw: how to draw it; the theme is not used, faces are the caller's
 * @out: (out caller-allocates): the characters, and the runs of one role
 *   as JSON arrays [start, length, role], in characters of the text
 * @error: return location for a #GError
 *
 * Returns: %TRUE when there was something to draw.
 */
gboolean
cmacs_lql_chart_text (guint id, const CmacsLqlDraw *draw,
                      CmacsLqlDrawing *out, GError **error)
{
  g_autoptr (LqlChartModel) model = model_of (id, draw, error);
  g_autoptr (LqlChartCanvas) canvas = NULL;
  GString *text, *map;
  guint height, row, col, at = 0;

  memset (out, 0, sizeof *out);
  if (model == NULL)
    return FALSE;
  height = draw->height;
  if (height == 0)
    height = model->kind == LQL_CHART_HEATMAP
      ? MAX (model->rows->len, 1u) + 3 + (model->title != NULL ? 1 : 0) : 20;
  canvas = lql_chart_canvas_render (model, draw->width, height,
                                    draw->unicode);
  if (canvas == NULL)
    {
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_FAILED,
                   "the chart could not be drawn");
      return FALSE;
    }
  text = g_string_new (NULL);
  map = g_string_new ("[");
  for (row = 0; row < canvas->height; row++)
    {
      const gunichar *glyphs = canvas->glyphs + row * canvas->width;
      const gint16 *roles = canvas->roles + row * canvas->width;
      guint end = canvas->width;

      while (end > 0 && glyphs[end - 1] == ' ')
        end--;
      for (col = 0; col < end;)
        {
          guint start = col;
          gint16 role = roles[col];

          for (; col < end && roles[col] == role; col++)
            g_string_append_unichar (text, glyphs[col]);
          if (role != LQL_CHART_ROLE_NONE)
            g_string_append_printf (map, "%s[%u,%u,%d]",
                                    map->len > 1 ? "," : "",
                                    at + start, col - start, role);
        }
      g_string_append_c (text, '\n');
      at += end + 1;
    }
  g_string_append_c (map, ']');
  out->width = canvas->width;
  out->height = canvas->height;
  out->text = g_string_free (text, FALSE);
  out->map = g_string_free (map, FALSE);
  return TRUE;
}

/**
 * cmacs_lql_svg_to_png:
 * @svg: an SVG document
 * @path: where to write the PNG
 * @error: return location for a #GError
 *
 * Draw @svg with librsvg, at its own size, into a PNG file.
 *
 * Returns: %TRUE on success; never when built without librsvg and cairo.
 */
gboolean
cmacs_lql_svg_to_png (const gchar *svg, const gchar *path, GError **error)
{
#if defined HAVE_RSVG && defined USE_CAIRO
  RsvgHandle *handle;
  RsvgRectangle viewport = { 0, 0, 0, 0 };
  cairo_surface_t *surface;
  cairo_t *cr;
  cairo_status_t status;
  gdouble width = 0, height = 0;
  gboolean ok;

  handle = rsvg_handle_new_from_data ((const guint8 *) svg, strlen (svg),
                                      error);
  if (handle == NULL)
    return FALSE;
  if (!rsvg_handle_get_intrinsic_size_in_pixels (handle, &width, &height)
      || width < 1 || height < 1 || width > 16384 || height > 16384)
    {
      g_object_unref (handle);
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_INVALID_DATA,
                   "the SVG has no usable size");
      return FALSE;
    }
  viewport.width = width;
  viewport.height = height;
  surface = cairo_image_surface_create (CAIRO_FORMAT_ARGB32, (gint) width,
                                        (gint) height);
  cr = cairo_create (surface);
  ok = rsvg_handle_render_document (handle, cr, &viewport, error);
  cairo_destroy (cr);
  if (ok)
    {
      status = cairo_surface_write_to_png (surface, path);
      if (status != CAIRO_STATUS_SUCCESS)
        {
          g_set_error (error, G_IO_ERROR, G_IO_ERROR_FAILED, "%s: %s", path,
                       cairo_status_to_string (status));
          ok = FALSE;
        }
    }
  cairo_surface_destroy (surface);
  g_object_unref (handle);
  return ok;
#else
  (void) svg;
  (void) path;
  g_set_error (error, G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED,
               "this cmacs was built without librsvg");
  return FALSE;
#endif
}

#endif /* HAVE_CMACS_LQL */
