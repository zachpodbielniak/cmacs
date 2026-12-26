/* cmacs-podomation.c — Podomation automation engine integration
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Links against libpodomation-1.0.  Provides DEFUNs for engine lifecycle,
 * DSL evaluation, pod management, REPL, and event emission.
 */

#include <config.h>

#ifdef HAVE_CMACS_PODOMATION

#include <podomation.h>
#include "lisp.h"
#include "coding.h"
#include "cmacs-podomation.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-glib-loop.h"
#include "pod-cmacs-module.h"
#include <gmodule.h>

#ifdef HAVE_CMACS_GOWL
#include "pod-gowl-module.h"
#endif

/* ── State ─────────────────────────────────────────────────────────── */

/* The shared PodEngine, created via PodRepl so REPL and engine share
   the same module manager and pod namespace. */
static PodEngine *cmacs_pod_engine = NULL;
static PodRepl   *cmacs_pod_repl   = NULL;

/* The built-in cmacs PodModule template (borrowed from the manager). */
static PodModule *cmacs_pod_cmacs_module = NULL;

/* What drives the engine's own context; see "The engine's context". */
static GSource *cmacs_pod_pump = NULL;

PodEngine *
cmacs_podomation_get_engine (void)
{
  return cmacs_pod_engine;
}

PodModule *
cmacs_podomation_get_cmacs_module (void)
{
  return cmacs_pod_cmacs_module;
}

/* ── Helpers ───────────────────────────────────────────────────────── */

static Lisp_Object
pod_health_to_symbol (PodPodHealth h)
{
  switch (h)
    {
    case POD_POD_HEALTH_HEALTHY:    return intern ("healthy");
    case POD_POD_HEALTH_DEGRADED:   return intern ("degraded");
    case POD_POD_HEALTH_FAILED:     return intern ("failed");
    case POD_POD_HEALTH_RECOVERING: return intern ("recovering");
    default:                        return intern ("unknown");
    }
}

static Lisp_Object
repl_kind_to_symbol (PodReplResultKind k)
{
  switch (k)
    {
    case POD_REPL_RESULT_EMPTY:    return intern ("empty");
    case POD_REPL_RESULT_VALUE:    return intern ("value");
    case POD_REPL_RESULT_OUTPUT:   return intern ("output");
    case POD_REPL_RESULT_ERROR:    return intern ("error");
    case POD_REPL_RESULT_INFO:     return intern ("info");
    case POD_REPL_RESULT_QUIT:     return intern ("quit");
    case POD_REPL_RESULT_CONTINUE: return intern ("continue");
    default:                       return intern ("unknown");
    }
}

/* Convert Lisp alist ((key . val) ...) to GVariant a{sv}. */
static GVariant *
alist_to_variant (Lisp_Object alist)
{
  GVariantBuilder builder;
  Lisp_Object tail;

  g_variant_builder_init (&builder, G_VARIANT_TYPE ("a{sv}"));

  for (tail = alist; CONSP (tail); tail = XCDR (tail))
    {
      Lisp_Object pair = XCAR (tail);
      if (!CONSP (pair))
	continue;
      Lisp_Object key = XCAR (pair);
      Lisp_Object val = XCDR (pair);

      const char *k = SYMBOLP (key) ? SSDATA (SYMBOL_NAME (key))
		    : STRINGP (key) ? SSDATA (key) : NULL;
      if (k == NULL)
	continue;

      /* A buffer name can hold bytes a GVariant refuses.  */
      g_autofree gchar *v = cmacs_dispatch_string_to_utf8 (val);

      g_variant_builder_add (&builder, "{sv}", k,
			     g_variant_new_string (v));
    }

  return g_variant_ref_sink (g_variant_builder_end (&builder));
}

/* ── The engine's context ──────────────────────────────────────────────
 *
 * The engine keeps a GMainContext of its own, and a source on the CMacs
 * context drives it.  While a handler that has no asynchronous form runs
 * on a worker thread, the engine waits for it in a nested loop on its
 * context, on the stack it made for the event.  Were that the CMacs
 * context, every callback cmacs has there -- MCP, D-Bus, a finished AI
 * request -- would be dispatched on that stack, Lisp included.  Here the
 * nested loop finds the engine's own sources only.  */

typedef struct
{
  GSource       source;
  GMainContext *context;
  GPollFD      *fds;		/* what is registered with the source */
  gint          n_fds;
  GPollFD      *query;		/* what the context asks for */
  gint          n_query;
  gint          priority;
} CmacsPodPump;

static gboolean
pod_pump_prepare (GSource *source, gint *timeout)
{
  CmacsPodPump *pump = (CmacsPodPump *) source;
  gboolean same;
  gint n, i;

  *timeout = -1;
  if (!g_main_context_acquire (pump->context))
    return FALSE;

  g_main_context_prepare (pump->context, &pump->priority);
  while ((n = g_main_context_query (pump->context, pump->priority, timeout,
				    pump->query, pump->n_query))
	 > pump->n_query)
    {
      pump->n_query = n;
      pump->query = g_renew (GPollFD, pump->query, n);
    }

  same = (n == pump->n_fds);
  for (i = 0; same && i < n; i++)
    same = (pump->fds[i].fd == pump->query[i].fd
	    && pump->fds[i].events == pump->query[i].events);
  if (!same)
    {
      for (i = 0; i < pump->n_fds; i++)
	g_source_remove_poll (source, &pump->fds[i]);
      pump->fds = g_renew (GPollFD, pump->fds, n);
      for (i = 0; i < n; i++)
	{
	  pump->fds[i] = pump->query[i];
	  pump->fds[i].revents = 0;
	  g_source_add_poll (source, &pump->fds[i]);
	}
      pump->n_fds = n;
    }

  g_main_context_release (pump->context);
  /* Ready or not, the inner context has to be asked in `check' before it
     can be dispatched.  Its timeout is 0 when something is ready.  */
  return FALSE;
}

static gboolean
pod_pump_check (GSource *source)
{
  CmacsPodPump *pump = (CmacsPodPump *) source;
  gboolean ready;

  if (!g_main_context_acquire (pump->context))
    return FALSE;
  ready = g_main_context_check (pump->context, pump->priority,
				pump->fds, pump->n_fds);
  g_main_context_release (pump->context);
  return ready;
}

static gboolean
pod_pump_dispatch (GSource *source, GSourceFunc callback, gpointer data)
{
  CmacsPodPump *pump = (CmacsPodPump *) source;

  (void) callback;
  (void) data;
  if (g_main_context_acquire (pump->context))
    {
      g_main_context_dispatch (pump->context);
      g_main_context_release (pump->context);
    }
  return G_SOURCE_CONTINUE;
}

static void
pod_pump_finalize (GSource *source)
{
  CmacsPodPump *pump = (CmacsPodPump *) source;

  g_free (pump->fds);
  g_free (pump->query);
  g_main_context_unref (pump->context);
}

static GSourceFuncs pod_pump_funcs = {
  pod_pump_prepare, pod_pump_check, pod_pump_dispatch, pod_pump_finalize,
  NULL, NULL
};

/* Give ENGINE its context and start driving it. */
static void
pod_pump_start (PodEngine *engine)
{
  CmacsPodPump *pump;

  cmacs_pod_pump = g_source_new (&pod_pump_funcs, sizeof (CmacsPodPump));
  pump = (CmacsPodPump *) cmacs_pod_pump;
  /* Polled without being owned: a worker's completion must wake it. */
  pump->context =
    g_main_context_new_with_flags (G_MAIN_CONTEXT_FLAGS_OWNERLESS_POLLING);
  g_source_set_static_name (cmacs_pod_pump, "cmacs-podomation");
  g_source_attach (cmacs_pod_pump, cmacs_glib_get_context ());
  pod_engine_set_main_context (engine, pump->context);
}

static void
pod_pump_stop (void)
{
  if (cmacs_pod_pump != NULL)
    {
      g_source_destroy (cmacs_pod_pump);
      g_clear_pointer (&cmacs_pod_pump, g_source_unref);
    }
}

/* ── Handlers that need Lisp ───────────────────────────────────────── */

/* Is this the main thread, on the stack the system gave it?  The engine's
   stacks are mappings, and those start 128 MB or more below the main
   stack; Emacs gives up on recursion long before it has used that much. */
static gboolean
pod_on_lisp_stack (void)
{
  const char *at = __builtin_frame_address (0);

  return (cmacs_glib_on_main_thread ()
	  && at < stack_bottom && stack_bottom - at < 100 * 1024 * 1024);
}

typedef struct
{
  CmacsPodFunc func;
  gchar       *event_name;
  GVariant    *params;		/* (nullable) */
  PodPending  *pending;		/* the completer's reference */
} CmacsPodCall;

static gboolean
pod_call_run (gpointer data)
{
  CmacsPodCall *call = data;
  GVariant *result = NULL;
  gboolean ok = FALSE;

  /* Stopped since: the pipe is gone, and what it wanted with it. */
  if (cmacs_pod_engine != NULL)
    ok = call->func (call->event_name, call->params, &result);
  pod_pending_complete (g_steal_pointer (&call->pending), result,
			ok ? NULL
			: g_error_new (G_IO_ERROR, G_IO_ERROR_FAILED,
				       "'%s' failed", call->event_name));
  return G_SOURCE_REMOVE;
}

static void
pod_call_free (gpointer data)
{
  CmacsPodCall *call = data;

  if (call->pending != NULL)
    pod_pending_complete (call->pending, NULL,
			  g_error_new_literal (G_IO_ERROR,
					       G_IO_ERROR_CANCELLED,
					       "never run"));
  g_clear_pointer (&call->params, g_variant_unref);
  g_free (call->event_name);
  g_free (call);
}

gboolean
cmacs_podomation_handle (CmacsPodFunc func, const gchar *event_name,
			 GVariant *params, GVariant **result)
{
  PodPending *pending = pod_pending_begin (0);
  GMainContext *pushed;
  CmacsPodCall *call;
  gboolean ok;

  if (pending == NULL)
    {
      GVariant *answer = NULL;

      /* Nothing to park: the REPL's direct call, say. */
      if (!pod_on_lisp_stack ())
	{
	  g_warning ("cmacs: '%s' needs the editor, which cannot be asked "
		     "from here", event_name);
	  return FALSE;
	}
      ok = func (event_name, params, &answer);
      if (result != NULL)
	*result = answer;
      else if (answer != NULL)
	g_variant_unref (g_variant_ref_sink (answer));
      return ok;
    }

  call = g_new0 (CmacsPodCall, 1);
  call->func = func;
  call->event_name = g_strdup (event_name);
  call->params = params != NULL ? g_variant_ref (params) : NULL;
  call->pending = pending;
  cmacs_glib_invoke_on_main (pod_call_run, call, pod_call_free);

  /* The engine starts an asynchronous handler with its context pushed as
     the thread's default.  The thread goes on without this stack now, and
     must not go on with that.  */
  pushed = g_main_context_get_thread_default ();
  if (pushed != pod_engine_get_main_context (cmacs_pod_engine))
    pushed = NULL;
  if (pushed != NULL)
    {
      g_main_context_ref (pushed);
      g_main_context_pop_thread_default (pushed);
    }
  ok = pod_pending_wait (pending, result, NULL);
  if (pushed != NULL)
    {
      g_main_context_push_thread_default (pushed);
      g_main_context_unref (pushed);
    }
  return ok;
}

typedef struct
{
  gchar    *event_name;
  GVariant *event_data;		/* (nullable) */
  GVariant *params;		/* (nullable) */
} CmacsPodWork;

static void
pod_work_free (gpointer data)
{
  CmacsPodWork *work = data;

  g_free (work->event_name);
  g_clear_pointer (&work->event_data, g_variant_unref);
  g_clear_pointer (&work->params, g_variant_unref);
  g_free (work);
}

static void
pod_task_answer (GTask *task, gboolean ok, GVariant *result,
		 const gchar *event_name)
{
  if (result != NULL)
    g_variant_take_ref (result);
  if (ok)
    g_task_return_pointer (task, result,
			   result ? (GDestroyNotify) g_variant_unref : NULL);
  else
    {
      g_clear_pointer (&result, g_variant_unref);
      g_task_return_new_error (task, G_IO_ERROR, G_IO_ERROR_FAILED,
			       "'%s' failed", event_name);
    }
}

static void
pod_work_thread (GTask *task, gpointer source, gpointer data,
		 GCancellable *cancellable)
{
  CmacsPodWork *work = data;
  GVariant *result = NULL;
  gboolean ok;

  if (g_cancellable_is_cancelled (cancellable))
    ok = FALSE;
  else
    ok = pod_event_handler_handle_event (POD_EVENT_HANDLER (source),
					 work->event_name, work->event_data,
					 work->params, &result);
  pod_task_answer (task, ok, result, work->event_name);
}

void
cmacs_podomation_handle_async (PodEventHandler *self, CmacsPodFunc func,
			       const gchar *event_name, GVariant *event_data,
			       GVariant *params, GCancellable *cancellable,
			       GAsyncReadyCallback callback,
			       gpointer user_data)
{
  g_autoptr (GTask) task = g_task_new (self, cancellable, callback,
				       user_data);

  /* What was done is reported as done, whoever stopped waiting for it. */
  g_task_set_check_cancellable (task, FALSE);

  if (func == NULL)
    {
      CmacsPodWork *work = g_new0 (CmacsPodWork, 1);

      work->event_name = g_strdup (event_name);
      work->event_data = event_data ? g_variant_ref (event_data) : NULL;
      work->params = params ? g_variant_ref (params) : NULL;
      g_task_set_task_data (task, work, pod_work_free);
      g_task_run_in_thread (task, pod_work_thread);
    }
  else
    {
      GVariant *result = NULL;
      gboolean ok = cmacs_podomation_handle (func, event_name, params,
					     &result);

      pod_task_answer (task, ok, result, event_name);
    }
}

/* ── Lifecycle DEFUNs ──────────────────────────────────────────────── */

DEFUN ("cmacs-podomation-start", Fcmacs_podomation_start,
       Scmacs_podomation_start, 0, 0, 0,
       doc: /* Start the podomation automation engine.
Creates a PodEngine via PodRepl, loads modules from the bundled and
user-configured directories (`cmacs-podomation-module-dirs'), registers
the built-in cmacs and gowl PodModules, and starts the engine in embedded
mode on the CMacs GMainContext.  Then puts the hooks in place that feed
the cmacs module its events, `on_buffer_save' and the rest.  */)
  (void)
{
  Lisp_Object dirs = Qnil, tail;
  GError *error = NULL;
  PodModuleManager *mgr;
  const gchar *module_dir;

  if (cmacs_pod_engine != NULL)
    xsignal1 (Qcmacs_podomation_error,
	      build_string ("Podomation engine already running"));

  /* All that can signal comes before there is an engine to leave behind. */
  tail = find_symbol_value (intern ("cmacs-podomation-module-dirs"));
  if (!BASE_EQ (tail, Qunbound))
    FOR_EACH_TAIL_SAFE (tail)
      if (STRINGP (XCAR (tail)))
	dirs = Fcons (ENCODE_FILE (Fexpand_file_name (XCAR (tail), Qnil)),
		      dirs);
  dirs = Fnreverse (dirs);

  /* Create REPL (which owns the engine). */
  cmacs_pod_repl = pod_repl_new ();
  cmacs_pod_engine = pod_repl_get_engine (cmacs_pod_repl);

  pod_pump_start (cmacs_pod_engine);

  /* Register built-in modules compiled into temacs.  Before the ones on
     disk, the first of a name being the one that stays: podomation ships
     a `cmacs' module too, which talks to the editor over D-Bus. */
  mgr = pod_engine_get_module_manager (cmacs_pod_engine);

  cmacs_pod_cmacs_module = pod_cmacs_module_new ();
  if (!pod_module_manager_register (mgr, cmacs_pod_cmacs_module))
    g_clear_object (&cmacs_pod_cmacs_module);

#ifdef HAVE_CMACS_GOWL
  {
    PodModule *gowl_mod = pod_gowl_module_new ();

    if (!pod_module_manager_register (mgr, gowl_mod))
      g_object_unref (gowl_mod);
  }
#endif

  /* The user's own modules, before the bundled ones for the same reason.
     Activated below with the rest. */
  for (; CONSP (dirs); dirs = XCDR (dirs))
    if (g_file_test (SSDATA (XCAR (dirs)), G_FILE_TEST_IS_DIR))
      pod_module_manager_load_from_directory (mgr, SSDATA (XCAR (dirs)));

  /* Load .so modules.  Try the in-tree dev path first, then the
     installed system path.  When embedded, the dev path is the build
     tree; the installed path is $libdir/podomation/modules/. */
  module_dir = NULL;
#ifdef CMACS_PODOMATION_MODULE_DIR
  if (g_file_test (CMACS_PODOMATION_MODULE_DIR, G_FILE_TEST_IS_DIR))
    module_dir = CMACS_PODOMATION_MODULE_DIR;
#endif
#ifdef PODOMATION_MODULEDIR
  if (module_dir == NULL
      && g_file_test (PODOMATION_MODULEDIR, G_FILE_TEST_IS_DIR))
    module_dir = PODOMATION_MODULEDIR;
#endif
  if (!pod_repl_load_modules (cmacs_pod_repl, module_dir, &error))
    {
      Lisp_Object msg = build_string (error->message);
      g_error_free (error);
      cmacs_pod_cmacs_module = NULL;
      cmacs_pod_engine = NULL;
      g_clear_object (&cmacs_pod_repl);
      pod_pump_stop ();
      xsignal1 (Qcmacs_podomation_error, msg);
    }

  /* Start the engine — attaches event sources to the GMainContext. */
  if (!pod_engine_start_embedded (cmacs_pod_engine, &error))
    {
      Lisp_Object msg = build_string (error->message);
      g_error_free (error);
      cmacs_pod_cmacs_module = NULL;
      cmacs_pod_engine = NULL;
      g_clear_object (&cmacs_pod_repl);
      pod_pump_stop ();
      xsignal1 (Qcmacs_podomation_error, msg);
    }

  /* The events come from Emacs hooks, and whoever starts the engine --
     the REPL, a tool, libreclaw -- expects them. */
  safe_calln (Qrequire, intern ("cmacs-podomation"), Qnil, Qt);
  if (!NILP (Ffboundp (intern ("cmacs-podomation--install-hooks"))))
    safe_calln (intern ("cmacs-podomation--install-hooks"));

  return Qt;
}

DEFUN ("cmacs-podomation-stop", Fcmacs_podomation_stop,
       Scmacs_podomation_stop, 0, 0, 0,
       doc: /* Stop the podomation automation engine.  */)
  (void)
{
  if (cmacs_pod_engine == NULL)
    return Qnil;

  pod_engine_stop (cmacs_pod_engine);
  cmacs_pod_cmacs_module = NULL;
  cmacs_pod_engine = NULL;
  g_clear_object (&cmacs_pod_repl);
  pod_pump_stop ();
  return Qt;
}

DEFUN ("cmacs-podomation-running-p", Fcmacs_podomation_running_p,
       Scmacs_podomation_running_p, 0, 0, 0,
       doc: /* Return non-nil if the podomation engine is running.  */)
  (void)
{
  if (cmacs_pod_engine == NULL)
    return Qnil;
  return pod_engine_is_running (cmacs_pod_engine) ? Qt : Qnil;
}

DEFUN ("cmacs-podomation-reload", Fcmacs_podomation_reload,
       Scmacs_podomation_reload, 0, 0, 0,
       doc: /* Hot-reload the podomation engine configuration.  */)
  (void)
{
  GError *error = NULL;

  if (cmacs_pod_engine == NULL)
    xsignal1 (Qcmacs_podomation_error,
	      build_string ("Podomation engine not running"));

  if (!pod_engine_reload_config (cmacs_pod_engine, &error))
    {
      Lisp_Object msg = build_string (error->message);
      g_error_free (error);
      xsignal1 (Qcmacs_podomation_error, msg);
    }
  return Qt;
}

/* ── DSL DEFUNs ────────────────────────────────────────────────────── */

DEFUN ("cmacs-podomation-load-file", Fcmacs_podomation_load_file,
       Scmacs_podomation_load_file, 1, 1, 0,
       doc: /* Load and parse a .pod DSL file.
FILE is the path to the file.  */)
  (Lisp_Object file)
{
  GError *error = NULL;
  gchar *contents;
  gsize len;

  CHECK_STRING (file);
  if (cmacs_pod_engine == NULL)
    xsignal1 (Qcmacs_podomation_error,
	      build_string ("Podomation engine not running"));

  if (!g_file_get_contents (SSDATA (file), &contents, &len, &error))
    {
      Lisp_Object msg = build_string (error->message);
      g_error_free (error);
      xsignal1 (Qcmacs_podomation_error, msg);
    }

  if (!pod_engine_parse_dsl (cmacs_pod_engine, contents, &error))
    {
      Lisp_Object msg = build_string (error->message);
      g_error_free (error);
      g_free (contents);
      xsignal1 (Qcmacs_podomation_error, msg);
    }

  g_free (contents);
  return Qt;
}

DEFUN ("cmacs-podomation-eval-dsl", Fcmacs_podomation_eval_dsl,
       Scmacs_podomation_eval_dsl, 1, 1, 0,
       doc: /* Parse and execute a podomation DSL string.
DSL is the DSL source text.  */)
  (Lisp_Object dsl)
{
  GError *error = NULL;

  CHECK_STRING (dsl);
  if (cmacs_pod_engine == NULL)
    xsignal1 (Qcmacs_podomation_error,
	      build_string ("Podomation engine not running"));

  if (!pod_engine_parse_dsl (cmacs_pod_engine, SSDATA (dsl), &error))
    {
      Lisp_Object msg = build_string (error->message);
      g_error_free (error);
      xsignal1 (Qcmacs_podomation_error, msg);
    }
  return Qt;
}

/* ── Pod management DEFUNs ─────────────────────────────────────────── */

DEFUN ("cmacs-podomation-list-pods", Fcmacs_podomation_list_pods,
       Scmacs_podomation_list_pods, 0, 0, 0,
       doc: /* Return an alist of active pod names and health.
Each element is (NAME . HEALTH) where HEALTH is a symbol:
healthy, degraded, failed, or recovering.  */)
  (void)
{
  GPtrArray *pods;
  Lisp_Object result = Qnil;
  guint i;

  if (cmacs_pod_engine == NULL)
    return Qnil;

  pods = pod_engine_get_pods (cmacs_pod_engine);
  for (i = 0; i < pods->len; i++)
    {
      PodPod *pod = g_ptr_array_index (pods, i);
      const gchar *name = pod_pod_get_name (pod);
      PodPodHealth health = pod_pod_get_health (pod);

      result = Fcons (Fcons (build_string (name),
			     pod_health_to_symbol (health)),
		      result);
    }
  return Fnreverse (result);
}

DEFUN ("cmacs-podomation-list-modules", Fcmacs_podomation_list_modules,
       Scmacs_podomation_list_modules, 0, 0, 0,
       doc: /* Return a list of loaded podomation module names.  */)
  (void)
{
  PodModuleManager *mgr;
  GList *modules, *l;
  Lisp_Object result = Qnil;

  if (cmacs_pod_engine == NULL)
    return Qnil;

  mgr = pod_engine_get_module_manager (cmacs_pod_engine);
  modules = pod_module_manager_list_modules (mgr);

  for (l = modules; l != NULL; l = l->next)
    {
      PodModule *mod = POD_MODULE (l->data);
      const gchar *name = pod_module_get_name (mod);
      result = Fcons (build_string (name), result);
    }

  g_list_free (modules);
  return Fnreverse (result);
}

/* ── REPL DEFUNs ───────────────────────────────────────────────────── */

DEFUN ("cmacs-podomation-repl-eval", Fcmacs_podomation_repl_eval,
       Scmacs_podomation_repl_eval, 1, 1, 0,
       doc: /* Evaluate a line of input in the podomation REPL.
LINE is a string of DSL input.
Returns a cons (KIND . TEXT) where KIND is a symbol:
empty, value, output, error, info, quit, or continue.
TEXT is the result string, or nil.  */)
  (Lisp_Object line)
{
  GError *error = NULL;
  PodReplResult *result;
  Lisp_Object kind, text;

  CHECK_STRING (line);
  if (cmacs_pod_repl == NULL)
    xsignal1 (Qcmacs_podomation_error,
	      build_string ("Podomation engine not running"));

  result = pod_repl_eval (cmacs_pod_repl, SSDATA (line), &error);
  if (result == NULL)
    {
      Lisp_Object msg = build_string (error ? error->message
					    : "Unknown REPL error");
      if (error)
	g_error_free (error);
      xsignal1 (Qcmacs_podomation_error, msg);
    }

  kind = repl_kind_to_symbol (result->kind);
  text = result->text ? build_string (result->text) : Qnil;
  pod_repl_result_free (result);

  return Fcons (kind, text);
}

DEFUN ("cmacs-podomation-repl-complete", Fcmacs_podomation_repl_complete,
       Scmacs_podomation_repl_complete, 1, 1, 0,
       doc: /* Return completions for LINE at the end of the string.
Returns a list of completion strings.  */)
  (Lisp_Object line)
{
  GPtrArray *completions;
  Lisp_Object result = Qnil;
  guint i;

  CHECK_STRING (line);
  if (cmacs_pod_repl == NULL)
    return Qnil;

  completions = pod_repl_complete (cmacs_pod_repl, SSDATA (line),
				   (guint) SBYTES (line));
  if (completions == NULL)
    return Qnil;

  for (i = 0; i < completions->len; i++)
    result = Fcons (build_string (g_ptr_array_index (completions, i)),
		    result);

  g_ptr_array_unref (completions);
  return Fnreverse (result);
}

DEFUN ("cmacs-podomation-repl-prompt", Fcmacs_podomation_repl_prompt,
       Scmacs_podomation_repl_prompt, 0, 0, 0,
       doc: /* Return the current REPL prompt string.  */)
  (void)
{
  if (cmacs_pod_repl == NULL)
    return build_string ("podomation> ");
  return build_string (pod_repl_get_prompt (cmacs_pod_repl));
}

DEFUN ("cmacs-podomation-repl-reset", Fcmacs_podomation_repl_reset,
       Scmacs_podomation_repl_reset, 0, 0, 0,
       doc: /* Reset the REPL state (pods, variables, multi-line buffer).
Modules remain loaded.  */)
  (void)
{
  if (cmacs_pod_repl == NULL)
    xsignal1 (Qcmacs_podomation_error,
	      build_string ("Podomation engine not running"));
  pod_repl_reset (cmacs_pod_repl);
  return Qt;
}

/* ── Context and stats DEFUNs ──────────────────────────────────────── */

DEFUN ("cmacs-podomation-set-context", Fcmacs_podomation_set_context,
       Scmacs_podomation_set_context, 1, 1, 0,
       doc: /* Set the engine application context.
CONTEXT is an alist of (KEY . VALUE) pairs.  Keys should be strings
or symbols; values should be strings.  These become available in DSL
bindings as {context->key}.  */)
  (Lisp_Object context)
{
  GVariant *gv;

  if (cmacs_pod_engine == NULL)
    xsignal1 (Qcmacs_podomation_error,
	      build_string ("Podomation engine not running"));

  gv = alist_to_variant (context);
  pod_engine_set_context (cmacs_pod_engine, gv);
  g_variant_unref (gv);
  return Qt;
}

DEFUN ("cmacs-podomation-stats", Fcmacs_podomation_stats,
       Scmacs_podomation_stats, 0, 0, 0,
       doc: /* Return engine statistics as a plist.
Includes :events-dispatched, :handlers-called, :handlers-failed,
:pipe-chains-executed, and :start-time-us.  */)
  (void)
{
  const PodEngineStats *stats;
  Lisp_Object result = Qnil;

  if (cmacs_pod_engine == NULL)
    return Qnil;

  stats = pod_engine_get_stats (cmacs_pod_engine);

  result = Fcons (intern (":start-time-us"),
		  Fcons (make_fixnum ((EMACS_INT) stats->start_time_us),
			 result));
  result = Fcons (intern (":pipe-chains-executed"),
		  Fcons (make_fixnum ((EMACS_INT) stats->pipe_chains_executed),
			 result));
  result = Fcons (intern (":handlers-failed"),
		  Fcons (make_fixnum ((EMACS_INT) stats->handlers_failed),
			 result));
  result = Fcons (intern (":handlers-called"),
		  Fcons (make_fixnum ((EMACS_INT) stats->handlers_called),
			 result));
  result = Fcons (intern (":events-dispatched"),
		  Fcons (make_fixnum ((EMACS_INT) stats->events_dispatched),
			 result));

  return result;
}

/* ── Event emission ────────────────────────────────────────────────── */

DEFUN ("cmacs-podomation-emit-event", Fcmacs_podomation_emit_event,
       Scmacs_podomation_emit_event, 2, 2, 0,
       doc: /* Emit a podomation event from the cmacs module.
EVENT-NAME is a string (e.g. "on_buffer_save").
DATA is an alist of (KEY . VALUE) pairs for the event data.
Every pod declared from the module gets it:
  pod ed = cmacs->new();
  ed->on_buffer_save => notify->send("saved", "{event->file_name}");
Return t, or nil when the engine is not running.  */)
  (Lisp_Object event_name, Lisp_Object data)
{
  GVariant *gv = NULL;
  gchar *name;

  CHECK_STRING (event_name);
  if (cmacs_pod_engine == NULL)
    return Qnil;

  if (!NILP (data))
    gv = alist_to_variant (data);
  /* A copy: rules run Lisp, and Lisp may move strings.  */
  name = xstrdup (SSDATA (event_name));
  pod_cmacs_module_emit (name, gv);
  xfree (name);
  g_clear_pointer (&gv, g_variant_unref);
  return Qt;
}

/* ── Running a pod's rules by name ─────────────────────────────────── */

/* cmacs_pod__lookup_pod:
 * @name: (type Lisp_Object): the pod name, a Lisp string.
 *
 * The running engine's pod NAME.  Signals `cmacs-podomation-error'
 * when the engine is stopped or there is no such pod.
 *
 * Returns: (transfer none): the #PodPod.  */
static PodPod *
cmacs_pod__lookup_pod (Lisp_Object name)
{
  PodPod *pod;

  CHECK_STRING (name);
  if (cmacs_pod_engine == NULL)
    xsignal1 (Qcmacs_podomation_error,
	      build_string ("Podomation engine not running"));
  pod = pod_engine_get_pod (cmacs_pod_engine, SSDATA (name));
  if (pod == NULL)
    xsignal2 (Qcmacs_podomation_error, build_string ("No such pod"), name);
  return pod;
}

/* cmacs_pod__bound_events:
 * @pod: a #PodPod.
 *
 * The distinct event names @pod's bindings react to, in binding order.
 *
 * Returns: (type Lisp_Object): a Lisp list of strings.  */
static Lisp_Object
cmacs_pod__bound_events (PodPod *pod)
{
  GPtrArray  *bindings = pod_pod_get_bindings (pod);
  Lisp_Object out = Qnil;
  guint       i;

  for (i = 0; bindings != NULL && i < bindings->len; i++)
    {
      PodBinding  *b  = g_ptr_array_index (bindings, i);
      const gchar *ev = pod_binding_get_event_name (b);
      Lisp_Object  s;

      if (ev == NULL)
	continue;
      s = build_string (ev);
      if (NILP (Fmember (s, out)))
	out = Fcons (s, out);
    }
  return Fnreverse (out);
}

DEFUN ("cmacs-podomation-pod-events", Fcmacs_podomation_pod_events,
       Scmacs_podomation_pod_events, 1, 1, 0,
       doc: /* Return the event names pod NAME's rules are bound to.
A list of strings, in the order the bindings were declared: for
  pod standup = timer->new(3600000);
  standup->on_tick => notify->send("Stand up");
it is ("on_tick").  Signals `cmacs-podomation-error' when the engine is
not running or there is no pod NAME.  */)
  (Lisp_Object name)
{
  return cmacs_pod__bound_events (cmacs_pod__lookup_pod (name));
}

DEFUN ("cmacs-podomation-run-pod", Fcmacs_podomation_run_pod,
       Scmacs_podomation_run_pod, 1, 3, 0,
       doc: /* Run pod NAME's rules now, as if its source had fired EVENT.
EVENT is one of the event names its bindings react to (see
`cmacs-podomation-pod-events'); nil means the only one, and is an
error when the pod's rules react to several.  DATA is an alist of
(KEY . VALUE) for the event data, reachable as {event->KEY} in the
rules.

The event goes through the engine exactly as a real one would --
guards, pipes, result capture, health bookkeeping -- on this thread.
Returns the event name fired.  Signals `cmacs-podomation-error' when
the engine is not running, there is no such pod, the pod has no event
source, or EVENT cannot be determined.  */)
  (Lisp_Object name, Lisp_Object event, Lisp_Object data)
{
  PodPod     *pod = cmacs_pod__lookup_pod (name);
  PodModule  *src = pod_pod_get_source (pod);
  Lisp_Object events = cmacs_pod__bound_events (pod);
  GVariant   *gv = NULL;

  if (src == NULL || !POD_IS_EVENT_SOURCE (src))
    xsignal2 (Qcmacs_podomation_error,
	      build_string ("Pod has no event source"), name);
  if (NILP (event))
    {
      if (NILP (events))
	xsignal2 (Qcmacs_podomation_error,
		  build_string ("Pod has no rules"), name);
      if (!NILP (XCDR (events)))
	xsignal3 (Qcmacs_podomation_error,
		  build_string ("Pod reacts to several events; name one"),
		  name, events);
      event = XCAR (events);
    }
  CHECK_STRING (event);

  if (!NILP (data))
    gv = alist_to_variant (data);
  g_signal_emit_by_name (src, "event-fired", SSDATA (event), gv);
  if (gv != NULL)
    g_variant_unref (gv);
  return event;
}

/* ── Init ──────────────────────────────────────────────────────────── */

void
syms_of_cmacs_podomation (void)
{
  DEFSYM (Qcmacs_podomation_error, "cmacs-podomation-error");

  Fput (Qcmacs_podomation_error, Qerror_conditions,
	Fcons (Qcmacs_podomation_error, Fcons (Qerror, Qnil)));
  Fput (Qcmacs_podomation_error, Qerror_message,
	build_string ("Podomation engine error"));

  /* Lifecycle. */
  defsubr (&Scmacs_podomation_start);
  defsubr (&Scmacs_podomation_stop);
  defsubr (&Scmacs_podomation_running_p);
  defsubr (&Scmacs_podomation_reload);

  /* DSL. */
  defsubr (&Scmacs_podomation_load_file);
  defsubr (&Scmacs_podomation_eval_dsl);

  /* Pod management. */
  defsubr (&Scmacs_podomation_list_pods);
  defsubr (&Scmacs_podomation_list_modules);

  /* REPL. */
  defsubr (&Scmacs_podomation_repl_eval);
  defsubr (&Scmacs_podomation_repl_complete);
  defsubr (&Scmacs_podomation_repl_prompt);
  defsubr (&Scmacs_podomation_repl_reset);

  /* Context and stats. */
  defsubr (&Scmacs_podomation_set_context);
  defsubr (&Scmacs_podomation_stats);

  /* Event emission. */
  defsubr (&Scmacs_podomation_emit_event);

  /* Running a pod's rules by name. */
  defsubr (&Scmacs_podomation_pod_events);
  defsubr (&Scmacs_podomation_run_pod);
}

void
init_cmacs_podomation (void)
{
  /* Intentionally empty.  Engine is started from Elisp via
     cmacs-podomation-start, not during C init.  This keeps the
     pdumper image clean — no PodEngine state in the dump. */
}

#endif /* HAVE_CMACS_PODOMATION */
