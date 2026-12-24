/* pod-cmacs-module.c — CMacs PodModule for Emacs event/eval integration
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * DUAL PodModule implementing PodEventSource and PodEventHandler.
 *
 * As a source, emits Emacs lifecycle events (buffer save, kill, idle,
 * command execution, etc.) driven by hook functions installed from
 * the Elisp layer (cmacs-podomation.el).
 *
 * As a handler, provides buffer management, file I/O, shell commands,
 * clipboard, notifications, and Lisp eval.  Those that need Lisp run it
 * from Emacs's own loop while the rule waits (cmacs-podomation.h says
 * why): the actions post an expression and answer at once, the queries
 * answer with its value.  The rest (file ops, shell, notify) need no Lisp
 * and run on a worker thread.
 */

#include <config.h>

#ifdef HAVE_CMACS_PODOMATION

#include "pod-cmacs-module.h"
#include "lisp.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-glib-loop.h"
#include "cmacs-podomation.h"

#include <unistd.h>
#include <sys/wait.h>	/* WIFEXITED, WEXITSTATUS: POSIX puts them here; glibc also has them in stdlib.h */

/* ── Instance struct ───────────────────────────────────────────────── */

struct _PodCmacsModule
{
  PodModule parent_instance;
  gboolean  started;
};

/* The started instances.  `pod ed = cmacs->new()' makes one, and the
   engine listens to that, not to the template the manager holds.  Main
   thread only; borrowed, a stopped one takes itself off. */
static GPtrArray *live_sources = NULL;

/* ── Supported names ───────────────────────────────────────────────── */

static const gchar *source_events[] = {
  "on_buffer_save",
  "on_buffer_kill",
  "on_idle",
  "on_command",
  "on_after_init",
  "on_after_load",
  "on_post_command",
  "on_process_exit",
  "on_buffer_create",
  "on_window_focus",
  "on_region_change",
  "on_compile_finish",
  "on_hook",
  /* Speech events, fired from `cmacs-speech-event-functions'
   * (cmacs-speech.el) whatever engine produced them: a finished
   * transcript (text, feature, backend, model), a voice command that ran
   * (text, command), a wake keyword the spotter heard (keyword,
   * feature), an enrolled speaker recognised (name, score). */
  "on_transcription_ready",
  "on_voice_command",
  "on_keyword",
  "on_speaker",
  /* cmacs-gsurf browser events.  Fired by the Elisp page-event hook
   * handlers in `cmacs-gsurf.el' / `cmacs-gsurf-downloads.el'. */
  "on_gsurf_navigate",
  "on_gsurf_download",
  "on_gsurf_permission",
  "on_gsurf_crash",
  /* GNU's Eye geofence events.  Fired by `cmacs-gnuseye-geofence.el' when a
   * tracked entity enters or leaves a geofence.  Event data: fence, entity_id,
   * kind, label, lat, lon, distance_km, layer. */
  "on_geofence_enter",
  "on_geofence_exit",

  /* A standing LQL query's result changed.  Fired by
   * `cmacs-lql-watch-sinks.el' for a watch with an :event sink.  Event
   * data: watch, rows, diff (bounded JSON).  */
  "on_lql_watch",
  NULL
};

static const gchar *handler_funcs[] = {
  /* Lisp eval */
  "eval",
  "eval_async",
  /* Buffer actions */
  "save_buffer",
  "save_all",
  "kill_buffer",
  "switch_buffer",
  "revert_buffer",
  /* Buffer queries */
  "buffer_name",
  "buffer_file",
  "buffer_list",
  "major_mode",
  "region_text",
  "project_root",
  /* Navigation / editing */
  "message",
  "find_file",
  "set_variable",
  "run_command",
  "insert",
  "goto_line",
  "compile",
  "dired",
  /* Clipboard */
  "kill_new",
  "current_kill",
  /* File operations (pure GLib, no Lisp) */
  "shell_command",
  "write_file",
  "read_file",
  "append_file",
  "delete_file",
  "rename_file",
  "copy_file",
  "file_exists",
  "mkdir",
  /* Notification (pure GLib) */
  "notify",
  /* cmacs-piper voice action. */
  "speak",
  NULL
};

/* ── PodEventSource interface ──────────────────────────────────────── */

static gboolean
cmacs_source_start (PodEventSource *self, GMainContext *context,
		    GError **error)
{
  PodCmacsModule *mod = POD_CMACS_MODULE (self);
  (void) context;
  (void) error;
  if (!mod->started)
    {
      if (live_sources == NULL)
	live_sources = g_ptr_array_new ();
      g_ptr_array_add (live_sources, mod);
    }
  mod->started = TRUE;
  return TRUE;
}

static void
cmacs_source_stop (PodEventSource *self)
{
  PodCmacsModule *mod = POD_CMACS_MODULE (self);
  if (mod->started)
    g_ptr_array_remove (live_sources, mod);
  mod->started = FALSE;
}

void
pod_cmacs_module_emit (const gchar *event_name, GVariant *event_data)
{
  g_autoptr (GPtrArray) sources = NULL;
  guint i;

  if (live_sources == NULL || live_sources->len == 0)
    return;

  /* A rule may declare a pod, or stop the engine. */
  sources = g_ptr_array_new_with_free_func (g_object_unref);
  for (i = 0; i < live_sources->len; i++)
    g_ptr_array_add (sources, g_object_ref (g_ptr_array_index (live_sources,
							       i)));
  if (event_data != NULL)
    g_variant_ref_sink (event_data);
  for (i = 0; i < sources->len; i++)
    if (POD_CMACS_MODULE (g_ptr_array_index (sources, i))->started)
      g_signal_emit_by_name (g_ptr_array_index (sources, i), "event-fired",
			     event_name, event_data);
  g_clear_pointer (&event_data, g_variant_unref);
}

static PodEventKind
cmacs_source_get_event_kind (PodEventSource *self)
{
  (void) self;
  return POD_EVENT_KIND_CUSTOM;
}

static const gchar *const *
cmacs_source_get_supported_events (PodEventSource *self)
{
  (void) self;
  return source_events;
}

static void
cmacs_source_init (PodEventSourceInterface *iface)
{
  iface->start                = cmacs_source_start;
  iface->stop                 = cmacs_source_stop;
  iface->get_event_kind       = cmacs_source_get_event_kind;
  iface->get_supported_events = cmacs_source_get_supported_events;
}

/* ── Lisp eval via idle dispatch ───────────────────────────────────── */

typedef struct
{
  gchar *expression;
} CmacsIdleEval;

static gboolean
cmacs_idle_eval_cb (gpointer data)
{
  CmacsIdleEval *req = data;
  GError *error = NULL;
  gchar *result;

  result = cmacs_dispatch_eval (req->expression, &error);
  g_free (result);
  if (error)
    g_error_free (error);
  g_free (req->expression);
  g_free (req);
  return G_SOURCE_REMOVE;
}

static gboolean
cmacs_idle_message_cb (gpointer data)
{
  gchar *text = data;
  cmacs_dispatch_message (text);
  g_free (text);
  return G_SOURCE_REMOVE;
}

static gboolean
cmacs_idle_find_file_cb (gpointer data)
{
  gchar *path = data;
  cmacs_dispatch_find_file (path);
  g_free (path);
  return G_SOURCE_REMOVE;
}

/* Helper: extract string at position N from params tuple. */
static const gchar *
get_param_string (GVariant *params, gsize n)
{
  if (params == NULL)
    return NULL;
  if (g_variant_is_of_type (params, G_VARIANT_TYPE_STRING))
    return n == 0 ? g_variant_get_string (params, NULL) : NULL;
  if (g_variant_is_of_type (params, G_VARIANT_TYPE_TUPLE))
    {
      if (n >= g_variant_n_children (params))
	return NULL;
      GVariant *child = g_variant_get_child_value (params, n);
      const gchar *s = g_variant_get_string (child, NULL);
      g_variant_unref (child);
      return s;
    }
  return NULL;
}

/* ── Lisp values ───────────────────────────────────────────────────── */

/* The value of EXPRESSION as text: a string as it is, anything else as it
   prints.  NULL on error.  Caller frees. */
static gchar *
eval_to_raw_string (const gchar *expression)
{
  g_autoptr (GError) error = NULL;

  return cmacs_dispatch_eval_string (expression, &error);
}

/* Build an a{sv} result with a single "value" string key. */
static void
set_result_value (GVariant **result, const gchar *value)
{
  GVariantBuilder rb;

  if (result == NULL)
    return;

  g_variant_builder_init (&rb, G_VARIANT_TYPE ("a{sv}"));
  g_variant_builder_add (&rb, "{sv}", "value",
			 pod_variant_new_string_lossy (value ? value : ""));
  *result = g_variant_builder_end (&rb);
}

/* Post a Lisp expression for async idle evaluation (fire-and-forget). */
static void
idle_eval (const gchar *expression)
{
  CmacsIdleEval *req = g_new0 (CmacsIdleEval, 1);
  req->expression = g_strdup (expression);
  cmacs_glib_invoke_on_main (cmacs_idle_eval_cb, req, NULL);
}

/* Build and post a formatted Lisp expression for idle evaluation. */
G_GNUC_PRINTF (1, 2) static void
idle_eval_fmt (const gchar *format, ...)
{
  va_list ap;
  gchar *expr;

  va_start (ap, format);
  expr = g_strdup_vprintf (format, ap);
  va_end (ap);

  CmacsIdleEval *req = g_new0 (CmacsIdleEval, 1);
  req->expression = expr;
  cmacs_glib_invoke_on_main (cmacs_idle_eval_cb, req, NULL);
}

/* ── Pure GLib handlers (no Lisp needed) ──────────────────────────── */

static gboolean
handle_shell_command (GVariant *params, GVariant **result)
{
  const gchar *cmd;
  gchar *out_text = NULL, *err_text = NULL;
  gchar exit_buf[16];
  gint exit_status = 0;
  GError *error = NULL;

  cmd = get_param_string (params, 0);
  if (cmd == NULL)
    return FALSE;

  g_spawn_command_line_sync (cmd, &out_text, &err_text,
			     &exit_status, &error);
  if (error != NULL)
    {
      g_error_free (error);
      g_free (out_text);
      g_free (err_text);
      return FALSE;
    }

  if (result != NULL)
    {
      GVariantBuilder rb;
      g_snprintf (exit_buf, sizeof exit_buf, "%d",
		  WIFEXITED (exit_status) ? WEXITSTATUS (exit_status)
					  : -1);
      g_variant_builder_init (&rb, G_VARIANT_TYPE ("a{sv}"));
      g_variant_builder_add (&rb, "{sv}", "stdout",
			     pod_variant_new_string_lossy (out_text ? out_text : ""));
      g_variant_builder_add (&rb, "{sv}", "stderr",
			     pod_variant_new_string_lossy (err_text ? err_text : ""));
      g_variant_builder_add (&rb, "{sv}", "exit_code",
			     g_variant_new_string (exit_buf));
      /* Alias "value" to stdout for simple pipe usage. */
      g_variant_builder_add (&rb, "{sv}", "value",
			     pod_variant_new_string_lossy (out_text ? out_text : ""));
      *result = g_variant_builder_end (&rb);
    }

  g_free (out_text);
  g_free (err_text);
  return TRUE;
}

static gboolean
handle_write_file (GVariant *params, gboolean append)
{
  const gchar *path, *content;
  GError *error = NULL;
  gboolean ok;

  path = get_param_string (params, 0);
  content = get_param_string (params, 1);
  if (path == NULL || content == NULL)
    return FALSE;

  if (append)
    {
      gchar *existing = NULL;
      GString *buf;

      g_file_get_contents (path, &existing, NULL, NULL);
      buf = g_string_new (existing ? existing : "");
      g_free (existing);
      g_string_append (buf, content);
      ok = g_file_set_contents (path, buf->str, buf->len, &error);
      g_string_free (buf, TRUE);
    }
  else
    ok = g_file_set_contents (path, content, -1, &error);

  if (error != NULL)
    g_error_free (error);
  return ok;
}

static gboolean
handle_read_file (GVariant *params, GVariant **result)
{
  const gchar *path;
  gchar *content = NULL;
  GError *error = NULL;

  path = get_param_string (params, 0);
  if (path == NULL)
    return FALSE;

  g_file_get_contents (path, &content, NULL, &error);
  if (error != NULL)
    {
      g_error_free (error);
      return FALSE;
    }

  set_result_value (result, content);
  g_free (content);
  return TRUE;
}

static gboolean
handle_file_exists (GVariant *params, GVariant **result)
{
  const gchar *path = get_param_string (params, 0);
  if (path == NULL)
    return FALSE;

  set_result_value (result, g_file_test (path, G_FILE_TEST_EXISTS)
			      ? "true" : "false");
  return TRUE;
}

static gboolean
handle_notify (GVariant *params)
{
  const gchar *title, *body;
  gchar *argv[4];
  GError *error = NULL;

  title = get_param_string (params, 0);
  body = get_param_string (params, 1);
  if (title == NULL)
    return FALSE;

  argv[0] = (gchar *) "notify-send";
  argv[1] = (gchar *) title;
  argv[2] = (gchar *) (body ? body : "");
  argv[3] = NULL;

  g_spawn_async (NULL, argv, NULL, G_SPAWN_SEARCH_PATH,
		 NULL, NULL, NULL, &error);
  if (error != NULL)
    {
      g_error_free (error);
      return FALSE;
    }
  return TRUE;
}

/* ── PodEventHandler interface ─────────────────────────────────────── */

/* The handlers that reach Lisp.  Runs on the main thread, on its own
   stack: `cmacs_podomation_handle' sees to that. */
static gboolean
cmacs_handle_in_lisp (const gchar *event_name, GVariant *params,
		      GVariant **result)
{
  /* ── Lisp eval ─────────────────────────────────────────────── */

  if (g_strcmp0 (event_name, "eval") == 0)
    {
      const gchar *expr = get_param_string (params, 0);
      if (expr == NULL)
	return FALSE;
      gchar *val = eval_to_raw_string (expr);
      set_result_value (result, val ? val : "");
      g_free (val);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "eval_async") == 0)
    {
      const gchar *expr = get_param_string (params, 0);
      if (expr == NULL)
	return FALSE;
      idle_eval (expr);
      return TRUE;
    }

  /* ── Buffer actions ────────────────────────────────────────── */

  if (g_strcmp0 (event_name, "save_buffer") == 0)
    {
      idle_eval ("(save-buffer)");
      return TRUE;
    }

  if (g_strcmp0 (event_name, "save_all") == 0)
    {
      idle_eval ("(save-some-buffers t)");
      return TRUE;
    }

  if (g_strcmp0 (event_name, "kill_buffer") == 0)
    {
      const gchar *name = get_param_string (params, 0);
      if (name != NULL)
	{
	  gchar *esc = cmacs_dispatch_lisp_escape (name);
	  idle_eval_fmt ("(kill-buffer \"%s\")", esc);
	  g_free (esc);
	}
      else
	idle_eval ("(kill-buffer)");
      return TRUE;
    }

  if (g_strcmp0 (event_name, "switch_buffer") == 0)
    {
      const gchar *name = get_param_string (params, 0);
      if (name == NULL)
	return FALSE;
      gchar *esc = cmacs_dispatch_lisp_escape (name);
      idle_eval_fmt ("(switch-to-buffer \"%s\")", esc);
      g_free (esc);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "revert_buffer") == 0)
    {
      idle_eval ("(revert-buffer t t)");
      return TRUE;
    }

  /* ── Buffer queries (synchronous, safe in dispatch context) ── */

  if (g_strcmp0 (event_name, "buffer_name") == 0)
    {
      gchar *val = eval_to_raw_string ("(buffer-name)");
      set_result_value (result, val);
      g_free (val);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "buffer_file") == 0)
    {
      gchar *val = eval_to_raw_string
	("(or (buffer-file-name) \"\")");
      set_result_value (result, val);
      g_free (val);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "buffer_list") == 0)
    {
      gchar *val = eval_to_raw_string
	("(mapconcat #'buffer-name (buffer-list) \"\\n\")");
      set_result_value (result, val);
      g_free (val);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "major_mode") == 0)
    {
      gchar *val = eval_to_raw_string
	("(symbol-name major-mode)");
      set_result_value (result, val);
      g_free (val);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "region_text") == 0)
    {
      gchar *val = eval_to_raw_string
	("(if (use-region-p)"
	 "  (buffer-substring-no-properties"
	 "    (region-beginning) (region-end))"
	 "  \"\")");
      set_result_value (result, val);
      g_free (val);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "project_root") == 0)
    {
      gchar *val = eval_to_raw_string
	("(or (and (fboundp 'project-root)"
	 "         (project-current)"
	 "         (project-root (project-current)))"
	 "    \"\")");
      set_result_value (result, val);
      g_free (val);
      return TRUE;
    }

  /* ── Navigation / editing ──────────────────────────────────── */

  if (g_strcmp0 (event_name, "message") == 0)
    {
      const gchar *text = get_param_string (params, 0);
      if (text == NULL)
	return FALSE;
      cmacs_glib_invoke_on_main (cmacs_idle_message_cb, g_strdup (text),
				 NULL);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "find_file") == 0)
    {
      const gchar *path = get_param_string (params, 0);
      if (path == NULL)
	return FALSE;
      cmacs_glib_invoke_on_main (cmacs_idle_find_file_cb, g_strdup (path),
				 NULL);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "set_variable") == 0)
    {
      const gchar *var = get_param_string (params, 0);
      const gchar *val = get_param_string (params, 1);
      if (var == NULL || val == NULL)
	return FALSE;
      gchar *esc = cmacs_dispatch_lisp_escape (val);
      idle_eval_fmt ("(setq %s \"%s\")", var, esc);
      g_free (esc);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "run_command") == 0)
    {
      const gchar *cmd = get_param_string (params, 0);
      if (cmd == NULL)
	return FALSE;
      idle_eval_fmt ("(call-interactively '%s)", cmd);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "insert") == 0)
    {
      const gchar *text = get_param_string (params, 0);
      if (text == NULL)
	return FALSE;
      gchar *esc = cmacs_dispatch_lisp_escape (text);
      idle_eval_fmt ("(insert \"%s\")", esc);
      g_free (esc);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "goto_line") == 0)
    {
      const gchar *line = get_param_string (params, 0);
      if (line == NULL)
	return FALSE;
      idle_eval_fmt ("(goto-line %s)", line);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "compile") == 0)
    {
      const gchar *cmd = get_param_string (params, 0);
      if (cmd == NULL)
	return FALSE;
      gchar *esc = cmacs_dispatch_lisp_escape (cmd);
      idle_eval_fmt ("(compile \"%s\")", esc);
      g_free (esc);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "dired") == 0)
    {
      const gchar *path = get_param_string (params, 0);
      if (path == NULL)
	return FALSE;
      gchar *esc = cmacs_dispatch_lisp_escape (path);
      idle_eval_fmt ("(dired \"%s\")", esc);
      g_free (esc);
      return TRUE;
    }

  /* ── Clipboard ─────────────────────────────────────────────── */

  if (g_strcmp0 (event_name, "kill_new") == 0)
    {
      const gchar *text = get_param_string (params, 0);
      if (text == NULL)
	return FALSE;
      gchar *esc = cmacs_dispatch_lisp_escape (text);
      idle_eval_fmt ("(kill-new \"%s\")", esc);
      g_free (esc);
      return TRUE;
    }

  if (g_strcmp0 (event_name, "current_kill") == 0)
    {
      gchar *val = eval_to_raw_string
	("(or (current-kill 0 t) \"\")");
      set_result_value (result, val);
      g_free (val);
      return TRUE;
    }

  /* ── speak: whichever TTS engine M-x cmacs-speech chose ─────── */

  if (g_strcmp0 (event_name, "speak") == 0)
    {
      const gchar *text = get_param_string (params, 0);
      if (!text) return FALSE;
      /* Escaped for a Lisp string literal: a `"' or `\' in the text
         used to end the string and splice the rest into the form.  */
      g_autofree gchar *escaped = cmacs_dispatch_lisp_escape (text);
      g_autofree gchar *expr =
        g_strdup_printf ("(progn (require 'cmacs-speech) "
                         "(cmacs-speech-speak \"%s\" :feature 'reader))",
                         escaped);
      g_autoptr (GError) err = NULL;
      g_autofree gchar *r = cmacs_dispatch_eval (expr, &err);
      return r != NULL;
    }

  return FALSE;
}

/* The ones that do not, and need no particular thread. */
static gboolean
cmacs_handle_plain (const gchar *event_name, GVariant *params,
		    GVariant **result)
{
  /* ── File operations (pure GLib, no Lisp) ──────────────────── */

  if (g_strcmp0 (event_name, "shell_command") == 0)
    return handle_shell_command (params, result);

  if (g_strcmp0 (event_name, "write_file") == 0)
    return handle_write_file (params, FALSE);

  if (g_strcmp0 (event_name, "append_file") == 0)
    return handle_write_file (params, TRUE);

  if (g_strcmp0 (event_name, "read_file") == 0)
    return handle_read_file (params, result);

  if (g_strcmp0 (event_name, "file_exists") == 0)
    return handle_file_exists (params, result);

  if (g_strcmp0 (event_name, "delete_file") == 0)
    {
      const gchar *path = get_param_string (params, 0);
      if (path == NULL)
	return FALSE;
      return unlink (path) == 0;
    }

  if (g_strcmp0 (event_name, "rename_file") == 0)
    {
      const gchar *old_path = get_param_string (params, 0);
      const gchar *new_path = get_param_string (params, 1);
      if (old_path == NULL || new_path == NULL)
	return FALSE;
      return rename (old_path, new_path) == 0;
    }

  if (g_strcmp0 (event_name, "copy_file") == 0)
    {
      const gchar *src = get_param_string (params, 0);
      const gchar *dst = get_param_string (params, 1);
      GFile *sf, *df;
      GError *error = NULL;
      gboolean ok;

      if (src == NULL || dst == NULL)
	return FALSE;

      sf = g_file_new_for_path (src);
      df = g_file_new_for_path (dst);
      ok = g_file_copy (sf, df, G_FILE_COPY_OVERWRITE,
			NULL, NULL, NULL, &error);
      g_object_unref (sf);
      g_object_unref (df);
      if (error != NULL)
	g_error_free (error);
      return ok;
    }

  if (g_strcmp0 (event_name, "mkdir") == 0)
    {
      const gchar *path = get_param_string (params, 0);
      if (path == NULL)
	return FALSE;
      return g_mkdir_with_parents (path, 0755) == 0;
    }

  /* ── Notification (pure GLib) ──────────────────────────────── */

  if (g_strcmp0 (event_name, "notify") == 0)
    return handle_notify (params);

  return FALSE;
}

static gboolean
cmacs_handler_is_plain (const gchar *event_name)
{
  static const gchar *const plain[] = {
    "shell_command", "write_file", "read_file", "append_file",
    "delete_file", "rename_file", "copy_file", "file_exists", "mkdir",
    "notify", NULL
  };

  return g_strv_contains (plain, event_name);
}

static gboolean
cmacs_handle_event (PodEventHandler *handler,
		    const gchar     *event_name,
		    GVariant        *event_data,
		    GVariant        *params,
		    GVariant       **result)
{
  (void) handler;
  (void) event_data;

  if (result != NULL)
    *result = NULL;

  if (cmacs_handler_is_plain (event_name))
    return cmacs_handle_plain (event_name, params, result);
  return cmacs_podomation_handle (cmacs_handle_in_lisp, event_name, params,
				  result);
}

static void
cmacs_handle_event_async (PodEventHandler     *handler,
			  const gchar         *event_name,
			  GVariant            *event_data,
			  GVariant            *params,
			  GCancellable        *cancellable,
			  GAsyncReadyCallback  callback,
			  gpointer             user_data)
{
  cmacs_podomation_handle_async (handler,
				 cmacs_handler_is_plain (event_name)
				 ? NULL : cmacs_handle_in_lisp,
				 event_name, event_data, params, cancellable,
				 callback, user_data);
}

static const gchar *const *
cmacs_handler_get_supported (PodEventHandler *self)
{
  (void) self;
  return handler_funcs;
}

static void
cmacs_handler_init (PodEventHandlerInterface *iface)
{
  iface->handle_event           = cmacs_handle_event;
  iface->handle_event_async     = cmacs_handle_event_async;
  iface->get_supported_handlers = cmacs_handler_get_supported;
}

/* ── GObject boilerplate ───────────────────────────────────────────── */

G_DEFINE_FINAL_TYPE_WITH_CODE (PodCmacsModule, pod_cmacs_module,
			       POD_TYPE_MODULE,
  G_IMPLEMENT_INTERFACE (POD_TYPE_EVENT_SOURCE, cmacs_source_init)
  G_IMPLEMENT_INTERFACE (POD_TYPE_EVENT_HANDLER, cmacs_handler_init))

static const gchar *
cmacs_get_name (PodModule *self)
{
  (void) self;
  return "cmacs";
}

static const gchar *
cmacs_get_description (PodModule *self)
{
  (void) self;
  return "CMacs Emacs integration — events and eval";
}

static gboolean
cmacs_activate (PodModule *self)
{
  (void) self;
  return TRUE;
}

static void
cmacs_deactivate (PodModule *self)
{
  cmacs_source_stop (POD_EVENT_SOURCE (self));
}

static void
pod_cmacs_module_class_init (PodCmacsModuleClass *klass)
{
  PodModuleClass *mc = POD_MODULE_CLASS (klass);
  mc->get_name        = cmacs_get_name;
  mc->get_description = cmacs_get_description;
  mc->activate        = cmacs_activate;
  mc->deactivate      = cmacs_deactivate;
}

static void
pod_cmacs_module_init (PodCmacsModule *self)
{
  self->started = FALSE;
}

PodModule *
pod_cmacs_module_new (void)
{
  return g_object_new (POD_TYPE_CMACS_MODULE, NULL);
}

#endif /* HAVE_CMACS_PODOMATION */
