/* cmacs-mcp-tools-lql.c --- the LQL MCP tool that answers with an image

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

   The other LQL tools are registry tools (lisp/cmacs/
   cmacs-brigade-research.el).  This one is C because a registry tool
   answers with text, and a chart a model can look at is a picture.  */

#include <config.h>

#if defined HAVE_CMACS_MCP && defined HAVE_CMACS_LQL

#include <string.h>
#include <glib.h>
#include <glib/gstdio.h>
#include "lisp.h"

#include "cmacs-mcp-tools.h"
#include "cmacs-eval-dispatch.h"

static McpToolResult *
text_result (gboolean is_error, const gchar *text)
{
  McpToolResult *result = mcp_tool_result_new (is_error);

  mcp_tool_result_add_text (result, text);
  return result;
}

static gint
int_arg (JsonObject *a, const gchar *name)
{
  gint64 v = json_object_has_member (a, name)
    ? json_object_get_int_member_with_default (a, name, 0) : 0;

  return (gint) CLAMP (v, 0, 4096);
}

static McpToolResult *
handle_lql_chart (McpServer *s, const gchar *n, JsonObject *a, gpointer u)
{
  const gchar *query, *theme;
  g_autofree gchar *path = NULL;
  g_autofree gchar *epath = NULL;
  g_autofree gchar *equery = NULL;
  g_autofree gchar *etheme = NULL;
  g_autofree gchar *elisp = NULL;
  g_autofree gchar *out = NULL;
  g_autoptr (GError) error = NULL;
  McpToolResult *result;

  (void) s; (void) n; (void) u;
  query = json_object_get_string_member_with_default (a, "query", "");
  theme = json_object_get_string_member_with_default (a, "theme", "");
  if (query == NULL || *query == '\0')
    return text_result (TRUE, "missing query");
  path = cmacs_mcp_temp_path ("cmacs-lql-chart-XXXXXX.png");
  if (path == NULL)
    return text_result (TRUE, "cannot create a scratch file for the chart");

  equery = cmacs_dispatch_lisp_escape (query);
  etheme = cmacs_dispatch_lisp_escape (theme != NULL ? theme : "");
  epath = cmacs_dispatch_lisp_escape (path);
  /* The query is run by the dispatch, so its sources are redacted the
     way every query a model makes is.  */
  elisp = g_strdup_printf
    ("(progn (require 'cmacs-lql-chart-tools)"
     " (cmacs-lql-chart-mcp \"%s\" \"%s\" %d %d \"%s\"))",
     equery, etheme, int_arg (a, "width"), int_arg (a, "height"), epath);
  out = cmacs_dispatch_eval_string (elisp, &error);
  if (out == NULL || !g_str_has_prefix (out, "ok: "))
    {
      g_unlink (path);
      return text_result (TRUE, out != NULL ? out
                          : error != NULL ? error->message : "chart failed");
    }
  result = text_result (FALSE, out + strlen ("ok: "));
  if (!cmacs_mcp_result_add_png_file (result, path))
    g_unlink (path);
  return result;
}

void
cmacs_mcp_tools_lql_register (McpServer *server)
{
  g_autoptr (McpTool) tool = mcp_tool_new ("lql_chart",
    "Run an LQL query and return its rows drawn as a chart, as a PNG image "
    "you can look at.  End the query in a `chart' stage to say what to draw "
    "(chart line, x: time, y: requests, by: host; kinds: line, area, bar, "
    "stacked_bar, hbar, scatter, histogram, heatmap, sparkline, box, qq, "
    "density, errorbar, residual, roc, scree, survival, forest); "
    "without one it is inferred.  forecast, anomalies and changepoints are "
    "drawn with their intervals and marks.");

  mcp_tool_set_input_schema (tool, cmacs_mcp_schema_from_string (
    "{\"type\":\"object\",\"properties\":{"
    "\"query\":{\"type\":\"string\",\"description\":\"The LQL query\"},"
    "\"theme\":{\"type\":\"string\",\"description\":\"A chart theme such as "
    "nord or github-light; default: the editor's colours\"},"
    "\"width\":{\"type\":\"integer\",\"description\":\"Pixels (default 900)\"},"
    "\"height\":{\"type\":\"integer\",\"description\":\"Pixels (default 450)\"}"
    "},\"required\":[\"query\"]}"));
  /* No read-only hint: a query can run a program (exec).  */
  mcp_server_add_tool (server, tool, handle_lql_chart, NULL, NULL);
}

#endif /* HAVE_CMACS_MCP && HAVE_CMACS_LQL */
