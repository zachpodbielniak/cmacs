/* cmacs-ai-tools.c --- AiToolExecutor wrapper + Elisp custom tools.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Wraps `AiToolExecutor' (which carries ai-glib's built-in
 * bash/read/write/edit/glob/grep/web_fetch implementations) for use
 * from Elisp.  Custom tools registered from Elisp dispatch their
 * callback through the staticpro'd `Vcmacs_ai__tool_callbacks' hash
 * (Lisp_Object stays GC-rooted across the multi-turn loop) and run
 * synchronously on the cmacs main thread when the model invokes
 * them.
 *
 * The full multi-turn loop (`cmacs-ai-tools-run-async') drives
 * `ai_tool_executor_run' on a GThread worker and posts the final
 * answer back via the cookie pattern. */

#include <config.h>

#ifdef HAVE_CMACS_AI

#include "lisp.h"
/* ENCODE_FILE, for handing a directory name to a subprocess in the
 * filesystem's encoding rather than Emacs's internal one. */
#include "coding.h"
#include "cmacs-ai.h"
#include "cmacs-glib-loop.h"
#include "cmacs-eval-dispatch.h"

#ifdef HAVE_CMACS_MCP
#include "cmacs-mcp.h"
#include "cmacs-ai-mcp-bridge.h"
#endif

#include <ai-glib.h>
#include <glib.h>

/* ── Per-executor callback registry (staticpro'd) ───────────────── */
/* Keyed by composite "tool-name@executor-id" string so the same tool
 * name can have different implementations across executors.  The
 * value is the Elisp callable supplied at registration. */

static Lisp_Object Vcmacs_ai__tool_callbacks;
static guint       cmacs_ai__next_exec_id = 1;

/* The Emacs main GThread, set by init_cmacs_ai (declared in cmacs-ai.h).
 * Gates whether a tool callback may return a Lisp value to the model. */
GThread *cmacs_ai__main_gthread = NULL;

static void
cmacs_ai_tools__cb_init (void)
{
  if (!NILP (Vcmacs_ai__tool_callbacks)) return;
  Vcmacs_ai__tool_callbacks =
    CALLN (Fmake_hash_table, QCtest, Qequal);
}

static Lisp_Object
cmacs_ai_tools__cb_key (guint exec_id, const gchar *tool_name)
{
  g_autofree gchar *k = g_strdup_printf ("%u@%s", exec_id, tool_name);
  return build_string (k);
}

/* Drop every callback registered against EXEC_ID.
 *
 * The table is staticpro'd, so an entry left behind is a Lisp closure
 * rooted for the life of the process -- one per tool per executor, and
 * the brigade installs an agent's whole allowlist on each.  Freeing the
 * executor without this leaked them all, silently and permanently.
 *
 * Collected first and removed second: `maphash' must not mutate the
 * table it is walking.  */
static void
cmacs_ai_tools__cb_forget (guint exec_id)
{
  g_autofree gchar *prefix = NULL;
  Lisp_Object doomed = Qnil;
  ptrdiff_t plen;

  if (NILP (Vcmacs_ai__tool_callbacks)) return;

  prefix = g_strdup_printf ("%u@", exec_id);
  plen = strlen (prefix);

  DOHASH (XHASH_TABLE (Vcmacs_ai__tool_callbacks), k, v)
    {
      (void) v;
      if (STRINGP (k)
	  && SBYTES (k) >= plen
	  && memcmp (SSDATA (k), prefix, plen) == 0)
	doomed = Fcons (k, doomed);
    }

  for (; CONSP (doomed); doomed = XCDR (doomed))
    Fremhash (XCAR (doomed), Vcmacs_ai__tool_callbacks);
}

/* ── What the user lets a model do ──────────────────────────────── */

/* The value of `cmacs-ai-enabled-tools' or `cmacs-ai-tool-confirm' where
 * the caller is, Qnil when nobody set one: cmacs-ai.el, whose defcustoms
 * they are, need not be loaded.  Main thread only. */
static Lisp_Object
cmacs_ai_tools__option (const char *name, bool *bound)
{
  Lisp_Object v = find_symbol_value (intern_c_string (name));

  *bound = !BASE_EQ (v, Qunbound);
  return *bound ? v : Qnil;
}

/* Whether NAME is in LIST, a list of symbols or strings. */
static bool
cmacs_ai_tools__listed_p (Lisp_Object list, const char *name)
{
  FOR_EACH_TAIL_SAFE (list)
    {
      Lisp_Object e = XCAR (list);

      if (SYMBOLP (e))
        e = SYMBOL_NAME (e);
      if (STRINGP (e) && strcmp (SSDATA (e), name) == 0)
        return true;
    }
  return false;
}

/* Take off EXEC every built-in `cmacs-ai-enabled-tools' does not name.
 *
 * Removed, not refused: a tool that is not advertised and cannot be
 * executed is not there.  `ls' and `multi_edit' are not in the option's
 * default, which has always meant "all of them", so each follows the
 * tool it is a variant of.  A subagent (`task') is built by ai-glib with
 * the whole set, so it goes as soon as anything does. */
void
cmacs_ai_tools_apply_enabled (AiToolExecutor *exec)
{
  static const struct { const char *name; const char *with; } builtins[] = {
    { "bash", NULL }, { "read", NULL }, { "write", NULL }, { "edit", NULL },
    { "multi_edit", "edit" }, { "glob", NULL }, { "grep", NULL },
    { "ls", "glob" }, { "web_fetch", NULL },
  };
  bool bound, all = true;
  Lisp_Object enabled = cmacs_ai_tools__option ("cmacs-ai-enabled-tools",
                                                &bound);

  if (exec == NULL || !bound)
    return;
  for (size_t i = 0; i < G_N_ELEMENTS (builtins); i++)
    {
      const char *name = builtins[i].name;

      if (cmacs_ai_tools__listed_p (enabled, name)
          || (builtins[i].with != NULL
              && cmacs_ai_tools__listed_p (enabled, builtins[i].with)))
        continue;
      all = false;
      /* Only the built-in: a tool registered from Lisp under the same
       * name is the registrant's decision. */
      if (ai_tool_executor_is_builtin (exec, name))
        ai_tool_executor_unregister (exec, name);
    }
  if (!all)
    ai_tool_executor_set_features (
      exec, ai_tool_executor_get_features (exec)
            & ~AI_TOOL_FEATURE_SUBAGENTS);
}

/* Whether `cmacs-ai-tool-confirm' held anything when a tool loop was last
 * started, for its worker thread, which may not read a Lisp variable. */
static gint cmacs_ai_tools__confirm_set;

static bool
cmacs_ai_tools__confirm_p (void)
{
  bool bound;
  bool set = !NILP (cmacs_ai_tools__option ("cmacs-ai-tool-confirm", &bound));

  g_atomic_int_set (&cmacs_ai_tools__confirm_set, set);
  return set;
}

/* May the model's call of NAME with INPUT_JSON run?  Qt, or a string
 * saying why not, for the model to read.
 *
 * MAY_ASK says that a person can be prompted here, which is so only for
 * a DEFUN called from a command: from a GLib callback, a worker or batch
 * a question would wedge the editor or reach nobody, and the call is
 * refused.  Anything but Qt from Lisp is a refusal.  Main thread only. */
Lisp_Object
cmacs_ai_tool_verdict (const char *name, const char *input_json,
                       const char *id, bool may_ask)
{
  Lisp_Object fn = intern_c_string ("cmacs-ai--tool-verdict");
  Lisp_Object args[4], v;

  if (!cmacs_ai_tools__confirm_p ())
    return Qt;
  if (NILP (Ffboundp (fn)))
    cmacs_dispatch_safe_call1 (intern_c_string ("require"),
                               intern_c_string ("cmacs-ai"));
  args[0] = build_string (name);
  args[1] = build_string (input_json);
  args[2] = build_string (id);
  args[3] = may_ask ? Qt : Qnil;
  v = (may_ask
       ? calln (fn, args[0], args[1], args[2], args[3])
       : cmacs_dispatch_safe_callN_value (fn, 4, args));
  if (EQ (v, Qt) || STRINGP (v))
    return v;
  return build_string ("Not run: `cmacs-ai-tool-confirm' could not be asked");
}

/* ── Answers made before they are asked for ─────────────────────── */

/* The harness runs its tools before ai-glib's loop gets to them (see
 * cmacs-ai-harness.c), and leaves each answer on the call itself.  The
 * loop then finds it there instead of running the tool on Emacs's
 * thread. */
typedef struct
{
  gchar    *text;       /* owned; NULL: it may run, and has not yet */
  gboolean  is_error;
} CmacsAiAnswer;

#define CMACS_AI_ANSWER_KEY "cmacs-ai-answer"

static void
cmacs_ai_answer__free (gpointer data)
{
  CmacsAiAnswer *a = data;

  g_free (a->text);
  g_free (a);
}

void
cmacs_ai_tool_use_set_answer (AiToolUse *tool_use, const gchar *text,
                              gboolean is_error)
{
  CmacsAiAnswer *a = g_new0 (CmacsAiAnswer, 1);

  a->text = g_strdup (text);
  a->is_error = is_error;
  g_object_set_data_full (G_OBJECT (tool_use), CMACS_AI_ANSWER_KEY, a,
                          cmacs_ai_answer__free);
}

/* If TOOL_USE was answered already, return true with *RESULT the text, or
 * NULL and *ERROR set for a call that failed. */
gboolean
cmacs_ai_tool_use_get_answer (AiToolUse *tool_use, gchar **result,
                              GError **error)
{
  CmacsAiAnswer *a = g_object_get_data (G_OBJECT (tool_use),
                                        CMACS_AI_ANSWER_KEY);

  if (a == NULL || a->text == NULL)
    return FALSE;
  *result = a->is_error ? NULL : g_strdup (a->text);
  if (a->is_error)
    g_set_error_literal (error, AI_ERROR, AI_ERROR_TOOL_ERROR, a->text);
  return TRUE;
}

/* ── Executor handle registry ───────────────────────────────────── */

static GHashTable *cmacs_ai__executors = NULL;   /* guint -> AiToolExecutor* */
static GMutex      cmacs_ai__executor_mutex;

static void
cmacs_ai__executor_registry_init (void)
{
  static gboolean done = FALSE;
  if (done) return;
  done = TRUE;
  g_mutex_init (&cmacs_ai__executor_mutex);
  cmacs_ai__executors =
    g_hash_table_new_full (g_direct_hash, g_direct_equal,
                           NULL, g_object_unref);
}

AiToolExecutor *
cmacs_ai_tools_new_default (void)
{
  AiToolExecutor *exec = ai_tool_executor_new ();

  cmacs_ai_tools_apply_enabled (exec);
  cmacs_ai_tools_watch_approval (exec);
  return exec;
}

AiToolExecutor *
cmacs_ai_tools_lookup (guint handle)
{
  cmacs_ai__executor_registry_init ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  AiToolExecutor *exec = g_hash_table_lookup (cmacs_ai__executors,
                                              GUINT_TO_POINTER (handle));
  g_mutex_unlock (&cmacs_ai__executor_mutex);
  return exec;
}

/* ── Custom tool callback bridge ────────────────────────────────── */

typedef struct
{
  guint    exec_id;
  gchar   *tool_name;     /* owned */
} CmacsAiToolCtx;

static void
cmacs_ai_tool_ctx_free (gpointer p)
{
  CmacsAiToolCtx *c = p;
  if (!c) return;
  g_free (c->tool_name);
  g_free (c);
}

/* One Elisp tool call, marshalled from a worker thread to the main one.
 *
 * Everything crossing the boundary is a C string.  Emacs's allocator is
 * not thread-safe, so `build_string' -- and therefore every Lisp_Object
 * in this call -- has to happen on the main thread; a worker that built
 * them itself would corrupt the heap under a concurrent GC.  For the
 * same reason there is no Lisp_Object in this struct: one sitting in
 * C-heap memory across a GC is unrooted and would be collected. */
typedef struct
{
  gint      refs;          /* worker + pending main-thread source */
  guint     exec_id;
  gchar    *tool_name;     /* owned */
  gchar    *input_json;    /* owned */
  gchar    *tool_id;       /* owned */
  gchar    *result;        /* out, owned; NULL when error is set */
  gchar    *error;         /* out, owned */
  gboolean  gate;          /* only ask whether it may run */
  gboolean  done;
  gboolean  abandoned;     /* the worker has stopped waiting */
  GMutex    lock;
  GCond     cond;
} CmacsAiToolCall;

/* Reference counted, because the worker may give up waiting while the
 * main-thread source is still queued.  A stack-allocated struct could
 * not be abandoned -- the source would write into a dead frame -- so
 * whichever side finishes last frees it. */
static CmacsAiToolCall *
cmacs_ai_tool_call_new (guint exec_id, const gchar *tool_name,
                        const gchar *input_json, const gchar *tool_id)
{
  CmacsAiToolCall *c = g_new0 (CmacsAiToolCall, 1);
  c->refs       = 2;
  c->exec_id    = exec_id;
  c->tool_name  = g_strdup (tool_name);
  c->input_json = g_strdup (input_json);
  c->tool_id    = g_strdup (tool_id ? tool_id : "");
  g_mutex_init (&c->lock);
  g_cond_init (&c->cond);
  return c;
}

static void
cmacs_ai_tool_call_unref (CmacsAiToolCall *c)
{
  if (c == NULL || !g_atomic_int_dec_and_test (&c->refs))
    return;
  g_free (c->tool_name);
  g_free (c->input_json);
  g_free (c->tool_id);
  g_free (c->result);
  g_free (c->error);
  g_cond_clear (&c->cond);
  g_mutex_clear (&c->lock);
  g_free (c);
}

/* Run one Elisp tool on the main thread.  Always signals, on every
 * path: a worker is asleep on the condition and a path that returned
 * without signalling would leave it there for good. */
static gboolean
cmacs_ai_tool__call_on_main (gpointer user)
{
  CmacsAiToolCall *c = user;
  gboolean abandoned;

  /* Nobody is waiting any more: the run was cancelled, or the model has
   * been told that this call timed out.  Running it now would be doing
   * something that was called off. */
  g_mutex_lock (&c->lock);
  abandoned = c->abandoned;
  g_mutex_unlock (&c->lock);
  if (abandoned)
    {
      cmacs_ai_tool_call_unref (c);
      return G_SOURCE_REMOVE;
    }

  Lisp_Object key, cb = Qnil;

  if (!c->gate)
    {
      key = cmacs_ai_tools__cb_key (c->exec_id, c->tool_name);
      cb  = Fgethash (key, Vcmacs_ai__tool_callbacks, Qnil);
    }

  if (c->gate)
    {
      Lisp_Object v = cmacs_ai_tool_verdict (c->tool_name, c->input_json,
                                             c->tool_id, false);
      if (STRINGP (v))
        c->error = g_strdup (SSDATA (v));
    }
  else if (NILP (cb))
    c->error = g_strdup_printf ("cmacs-ai: no callback registered for tool %s",
                                c->tool_name);
  else
    {
      /* The callback is called as (CB NAME INPUT-JSON ID) and must
       * return a string.  safe_callN_value so a Lisp error in one tool
       * does not abort the whole loop. */
      Lisp_Object args[3];
      args[0] = build_string (c->tool_name);
      args[1] = build_string (c->input_json);
      args[2] = build_string (c->tool_id);

      Lisp_Object rv = cmacs_dispatch_safe_callN_value (cb, 3, args);
      if (STRINGP (rv))
        c->result = g_strdup (SSDATA (rv));
      else if (NILP (rv))
        c->error = g_strdup_printf ("cmacs-ai: tool '%s' returned nil",
                                    c->tool_name);
      else
        {
          /* Non-string, non-nil: hand the model its printed form. */
          Lisp_Object printed = Fprin1_to_string (rv, Qnil, Qnil);
          c->result = g_strdup (SSDATA (printed));
        }
    }

  g_mutex_lock (&c->lock);
  c->done = TRUE;
  g_cond_signal (&c->cond);
  g_mutex_unlock (&c->lock);
  cmacs_ai_tool_call_unref (c);
  return G_SOURCE_REMOVE;
}

/* The run was cancelled: wake the worker waiting on CALL.  Any thread. */
static void
cmacs_ai_tool__on_cancelled (GCancellable *cancellable, gpointer user)
{
  CmacsAiToolCall *c = user;

  (void) cancellable;
  g_mutex_lock (&c->lock);
  g_cond_signal (&c->cond);
  g_mutex_unlock (&c->lock);
}

/* Hand CALL to the main thread and wait for it, on a worker. */
static void
cmacs_ai_tool__wait (CmacsAiToolCall *call, GCancellable *cancellable,
                     gboolean *timed_out, gboolean *cancelled)
{
  gint64 deadline = g_get_monotonic_time ()
    + cmacs_ai_tool_call_timeout * G_TIME_SPAN_SECOND;
  gulong cancel_id = cancellable == NULL ? 0
    : g_cancellable_connect (cancellable,
                             G_CALLBACK (cmacs_ai_tool__on_cancelled),
                             call, NULL);

  g_main_context_invoke (cmacs_glib_get_context (),
                         cmacs_ai_tool__call_on_main, call);

  g_mutex_lock (&call->lock);
  while (!call->done && !*timed_out && !*cancelled)
    {
      if (g_cancellable_is_cancelled (cancellable))
        *cancelled = TRUE;
      else if (!g_cond_wait_until (&call->cond, &call->lock, deadline))
        *timed_out = !call->done;
    }
  call->abandoned = !call->done;
  g_mutex_unlock (&call->lock);
  /* Waits for a handler that is running, so not under the lock. */
  g_cancellable_disconnect (cancellable, cancel_id);
}

/* `approval-requested': ai-glib's own loop is about to run TOOL_USE.
 *
 * The loop of `cmacs-ai-tools-run-async' asks from its worker, which may
 * read no Lisp, so the question goes to the main thread -- where it is
 * inside a GLib callback and nobody can be prompted.  ai-glib tells the
 * model only that permission was denied; the reason goes to *Messages*,
 * where whoever set the option will look. */
static gint
cmacs_ai_tools__on_approval (AiToolExecutor *exec, AiToolUse *tool_use,
                             gpointer user_data)
{
  CmacsAiToolCall *call;
  CmacsAiAnswer *answer;
  JsonNode *in;
  g_autofree gchar *input_str = NULL;
  const gchar *name = ai_tool_use_get_name (tool_use);
  gboolean on_main = (cmacs_ai__main_gthread == NULL
                      || g_thread_self () == cmacs_ai__main_gthread);
  gboolean timed_out = FALSE, cancelled = FALSE, refused;

  (void) user_data;
  /* Decided when it was answered.  A callback gives the answer itself,
   * but a built-in left to the loop would run. */
  answer = g_object_get_data (G_OBJECT (tool_use), CMACS_AI_ANSWER_KEY);
  if (answer != NULL)
    return (answer->is_error && ai_tool_executor_is_builtin (exec, name)
            ? AI_TOOL_APPROVAL_DENY : AI_TOOL_APPROVAL_DEFAULT);
  if (on_main ? !cmacs_ai_tools__confirm_p ()
      : !g_atomic_int_get (&cmacs_ai_tools__confirm_set))
    return AI_TOOL_APPROVAL_DEFAULT;

  in = ai_tool_use_get_input (tool_use);
  input_str = in ? json_to_string (in, FALSE) : g_strdup ("{}");
  call = cmacs_ai_tool_call_new (0, name ? name : "", input_str,
                                 ai_tool_use_get_id (tool_use));
  call->gate = TRUE;
  if (on_main)
    cmacs_ai_tool__call_on_main (call);
  else
    cmacs_ai_tool__wait (call, NULL, &timed_out, &cancelled);
  refused = timed_out || call->error != NULL;
  cmacs_ai_tool_call_unref (call);
  return refused ? AI_TOOL_APPROVAL_DENY : AI_TOOL_APPROVAL_DEFAULT;
}

void
cmacs_ai_tools_watch_approval (AiToolExecutor *exec)
{
  g_signal_connect (exec, "approval-requested",
                    G_CALLBACK (cmacs_ai_tools__on_approval), NULL);
}

static gchar *
cmacs_ai_tool__elisp_dispatch (AiToolUse    *tool_use,
                               GCancellable *cancellable,
                               GError      **error,
                               gpointer      user_data)
{
  gchar *result = NULL;

  if (cmacs_ai_tool_use_get_answer (tool_use, &result, error))
    return result;
  if (g_cancellable_set_error_if_cancelled (cancellable, error))
    return NULL;

  CmacsAiToolCtx *ctx = user_data;
  JsonNode *in = ai_tool_use_get_input (tool_use);
  g_autofree gchar *input_str = in
    ? json_to_string (in, FALSE) : g_strdup ("{}");
  CmacsAiToolCall *call =
    cmacs_ai_tool_call_new (ctx->exec_id, ctx->tool_name, input_str,
                            ai_tool_use_get_id (tool_use));
  gboolean timed_out = FALSE;
  gboolean cancelled = FALSE;

  if (cmacs_ai__main_gthread != NULL
      && g_thread_self () == cmacs_ai__main_gthread)
    {
      /* Already on the main thread -- the synchronous `cmacs-ai-call'
       * path.  Going through the invoke would deadlock: the source
       * cannot run until this call returns. */
      cmacs_ai_tool__call_on_main (call);
    }
  else
    /* From `cmacs-ai-tools-run-async''s worker.  Hand the call to the
     * main thread and wait for its answer, so the model gets what the
     * tool actually returned.  This used to return the placeholder
     * string "(cmacs-ai tool dispatched)" and discard the real result,
     * which made every Elisp tool -- so every brigade tool -- useless
     * to an in-process agent. */
    cmacs_ai_tool__wait (call, cancellable, &timed_out, &cancelled);

  if (cancelled)
    {
      g_cancellable_set_error_if_cancelled (cancellable, error);
      cmacs_ai_tool_call_unref (call);
      return NULL;
    }

  if (timed_out)
    {
      /* Give up on this one tool rather than park the worker for the
       * rest of the session.  The source still holds a reference, so it
       * is free to fire later and write into a struct that is still
       * alive; whichever side unrefs last frees it. */
      g_set_error (error, AI_ERROR, AI_ERROR_TOOL_ERROR,
                   "cmacs-ai: tool '%s' timed out after %d seconds waiting "
                   "for the Emacs main thread",
                   ctx->tool_name, (int) cmacs_ai_tool_call_timeout);
      cmacs_ai_tool_call_unref (call);
      return NULL;
    }

  if (call->error != NULL)
    g_set_error_literal (error, AI_ERROR, AI_ERROR_INVALID_REQUEST,
                         call->error);
  else
    result = g_strdup (call->result);

  cmacs_ai_tool_call_unref (call);
  return result;
}

/* ── Adoption ───────────────────────────────────────────────────── */

/* Give EXEC a handle in the same registry `cmacs-ai-tools-new' uses.
 *
 * The handle is the currency the rest of cmacs-ai speaks: the MCP
 * bridge, the search provider and every custom Elisp tool are reached
 * through one, and a custom tool's callback is keyed on the exec id.  An
 * executor cmacs did not create -- the one an AiConversation makes for
 * itself -- had no way into that table, so a frontend holding a
 * conversation could not use any of it.
 *
 * Refs EXEC: the table's value-destroy is g_object_unref, so ownership
 * is symmetric with cmacs_ai_tools_new_default's.  */
guint
cmacs_ai_tools_adopt (AiToolExecutor *exec)
{
  guint h;

  if (exec == NULL) return 0;

  cmacs_ai__executor_registry_init ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  h = cmacs_ai__next_exec_id++;
  g_hash_table_insert (cmacs_ai__executors, GUINT_TO_POINTER (h),
                       g_object_ref (exec));
  g_mutex_unlock (&cmacs_ai__executor_mutex);

  return h;
}

/* The C half of `cmacs-ai-tools-free', for a GLib free path that must
 * not re-enter a DEFUN.  Dropping the callbacks is not optional: they
 * are Lisp objects in a staticpro'd table, so an executor forgotten
 * without this roots one closure per custom tool forever.  */
void
cmacs_ai_tools_drop (guint handle)
{
  if (handle == 0) return;

  cmacs_ai__executor_registry_init ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  g_hash_table_remove (cmacs_ai__executors, GUINT_TO_POINTER (handle));
  g_mutex_unlock (&cmacs_ai__executor_mutex);
  cmacs_ai_tools__cb_forget (handle);
}

/* ── DEFUNs ─────────────────────────────────────────────────────── */

DEFUN ("cmacs-ai-tools-new", Fcmacs_ai_tools_new,
       Scmacs_ai_tools_new, 0, 0, 0,
       doc: /* Create an AiToolExecutor with the default built-in
tools (bash, read, write, edit, glob, grep, ls, web_fetch).
Returns an integer handle.  Free with `cmacs-ai-tools-free'.  */)
  (void)
{
  cmacs_ai__executor_registry_init ();
  AiToolExecutor *exec = cmacs_ai_tools_new_default ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  guint h = cmacs_ai__next_exec_id++;
  g_hash_table_insert (cmacs_ai__executors, GUINT_TO_POINTER (h), exec);
  g_mutex_unlock (&cmacs_ai__executor_mutex);
  return make_uint (h);
}

DEFUN ("cmacs-ai-tools-free", Fcmacs_ai_tools_free,
       Scmacs_ai_tools_free, 1, 1, 0,
       doc: /* Free tool-executor HANDLE and forget its tool callbacks.  */)
  (Lisp_Object handle)
{
  CHECK_FIXNAT (handle);
  cmacs_ai__executor_registry_init ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  g_hash_table_remove (cmacs_ai__executors, GUINT_TO_POINTER (XFIXNUM (handle)));
  g_mutex_unlock (&cmacs_ai__executor_mutex);
  cmacs_ai_tools__cb_forget (XFIXNUM (handle));
  return Qt;
}

DEFUN ("cmacs-ai-tools-register",
       Fcmacs_ai_tools_register,
       Scmacs_ai_tools_register, 4, 4, 0,
       doc: /* Register CALLBACK as a custom tool on EXECUTOR.
NAME is the tool name (string), DESCRIPTION is its summary (string),
PARAMS is a list ((NAME TYPE DESCRIPTION REQUIRED-P [ITEM-SCHEMA]) ...).
ITEM-SCHEMA, only meaningful when TYPE is "array", is the JSON Schema
of one element as a string; it is published as the array's `items'.
CALLBACK is (lambda (NAME INPUT-JSON ID) ...) called when the model
invokes the tool.  */)
  (Lisp_Object executor, Lisp_Object name, Lisp_Object description,
   Lisp_Object params_and_callback)
{
  /* PARAMS and CALLBACK passed as a cons (PARAMS . CALLBACK) because
   * defsubr maxes at MANY for variadic; we keep arity fixed at 4. */
  CHECK_FIXNAT (executor);
  CHECK_STRING (name);
  CHECK_STRING (description);
  CHECK_CONS (params_and_callback);
  Lisp_Object params   = XCAR (params_and_callback);
  Lisp_Object callback = XCDR (params_and_callback);

  cmacs_ai__executor_registry_init ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  AiToolExecutor *exec = g_hash_table_lookup (cmacs_ai__executors,
                                              GUINT_TO_POINTER (XFIXNUM (executor)));
  g_mutex_unlock (&cmacs_ai__executor_mutex);
  if (exec == NULL) error ("cmacs-ai: bad executor handle");

  g_autoptr (AiTool) tool = ai_tool_new (SSDATA (name), SSDATA (description));
  Lisp_Object tail = params;
  FOR_EACH_TAIL_SAFE (tail)
    {
      Lisp_Object p = XCAR (tail);
      if (!CONSP (p)) continue;
      Lisp_Object pname = Fnth (make_fixnum (0), p);
      Lisp_Object ptype = Fnth (make_fixnum (1), p);
      Lisp_Object pdesc = Fnth (make_fixnum (2), p);
      Lisp_Object preq  = Fnth (make_fixnum (3), p);
      Lisp_Object pitem = Fnth (make_fixnum (4), p);
      if (!STRINGP (pname) || !STRINGP (ptype) || !STRINGP (pdesc))
        continue;
      /* An array that says what one element is: a bare
         {"type":"array"} is a schema no provider can act on, and
         Gemini refuses it outright.  */
      if (STRINGP (pitem) && strcmp (SSDATA (ptype), "array") == 0)
        ai_tool_add_array_parameter (tool, SSDATA (pname), SSDATA (pdesc),
                                     SSDATA (pitem), !NILP (preq));
      else
        ai_tool_add_parameter (tool, SSDATA (pname), SSDATA (ptype),
                               SSDATA (pdesc), !NILP (preq));
    }

  cmacs_ai_tools__cb_init ();
  Lisp_Object key = cmacs_ai_tools__cb_key (XFIXNUM (executor), SSDATA (name));
  Fputhash (key, callback, Vcmacs_ai__tool_callbacks);

  CmacsAiToolCtx *ctx = g_new0 (CmacsAiToolCtx, 1);
  ctx->exec_id   = XFIXNUM (executor);
  ctx->tool_name = g_strdup (SSDATA (name));
  ai_tool_executor_register_callback (exec, tool,
                                       cmacs_ai_tool__elisp_dispatch,
                                       ctx, cmacs_ai_tool_ctx_free);
  return Qt;
}

DEFUN ("cmacs-ai-tools-callback", Fcmacs_ai_tools_callback,
       Scmacs_ai_tools_callback, 2, 2, 0,
       doc: /* Return the Lisp callback of the tool NAME on EXECUTOR, or nil.
Nil when EXECUTOR has no such tool or the tool is not a Lisp one.  Of
several registered under one name it is the last, the one that runs.  */)
  (Lisp_Object executor, Lisp_Object name)
{
  CHECK_FIXNAT (executor);
  CHECK_STRING (name);
  if (NILP (Vcmacs_ai__tool_callbacks))
    return Qnil;
  return Fgethash (cmacs_ai_tools__cb_key (XFIXNUM (executor), SSDATA (name)),
                   Vcmacs_ai__tool_callbacks, Qnil);
}

/* Append a tool_result for TOOL_ID to the session with handle
 * SESSION_ID, if it still exists.  Every tool_use the model emitted
 * needs one, or the provider rejects the next request on the session --
 * so a cancelled or skipped call still gets an answer.  */
static void
cmacs_ai_tools__append_result (guint session_id, const gchar *tool_id,
                               const gchar *tool_name, const gchar *content,
                               gboolean is_error)
{
  CmacsAiSession *sess = cmacs_ai_session_lookup (session_id);
  if (sess == NULL)
    return;
  AiMessage *rm = ai_message_new_tool_result_with_name (tool_id, tool_name,
                                                        content, is_error);
  cmacs_ai_session_append_message_obj (sess, rm);
  g_object_unref (rm);
}

/* ── Async tool-loop runner ─────────────────────────────────────── */

/* Read once, on the main thread, at the point of use.  DEFVAR_INT
 * variables are plain C globals a user can set from Lisp at any time; the
 * indirection is only so the clamp lives in one place. */
static gint
cmacs_ai_tools__history_limit (void)
{
  return (gint) cmacs_ai_history_limit;
}

typedef struct
{
  AiToolExecutor *exec;     /* owned ref */
  AiProvider     *provider; /* owned ref */
  GList          *messages; /* (transfer container); each AiMessage owned */
  gchar          *system_prompt;
  gint            max_tokens;
  uint64_t        cb_cookie;
  /* The session's, so `cmacs-ai-chat-cancel' and freeing the session
   * reach the run: it is asked before each request and inside tools. */
  GCancellable   *cancellable; /* owned ref */
  gchar          *result;   /* set in worker; read on main */
  GError         *error;    /* set in worker; read on main */
  /* Which session to fold the run's own messages back into, by handle
   * rather than by pointer: the session may be freed while the worker is
   * still going, and a stale pointer would be dereferenced on the main
   * thread long after.  Zero means do not fold anything back. */
  guint           session_id;
  /* (transfer full) the assistant turns and tool results the run
   * produced.  Set in the worker, consumed on the main thread. */
  GList          *new_messages;
} CmacsAiToolsJob;

static void
cmacs_ai_tools_job__free (CmacsAiToolsJob *j)
{
  if (!j) return;
  g_clear_object (&j->exec);
  g_clear_object (&j->provider);
  g_clear_object (&j->cancellable);
  g_list_free_full (j->messages, g_object_unref);
  g_list_free_full (j->new_messages, g_object_unref);
  g_free (j->system_prompt);
  g_free (j->result);
  if (j->error) g_error_free (j->error);
  g_free (j);
}

static gboolean
cmacs_ai_tools__main_done (gpointer user)
{
  CmacsAiToolsJob *j = user;
  Lisp_Object payload;

  cmacs_ai_session_clear_cancellable (cmacs_ai_session_lookup (j->session_id),
                                      j->cancellable);

  /* Fold the run's own messages back into the session before the
   * callback fires, so anything the callback does -- including starting
   * the next turn -- sees a session that remembers this one.
   *
   * Without this the tool executor's work was simply discarded: it
   * copies the caller's message list, appends the assistant turns and
   * tool results to its copy, and frees the lot.  A second turn on the
   * same session therefore showed the model its original instruction and
   * the new question, with no trace of what it had already said or
   * done -- which is not a continued conversation, just a fresh one
   * wearing the same handle.
   *
   * Looked up by handle here: freeing the session mid-run is legal, and
   * finding it gone simply means there is nothing to fold into. */
  if (j->session_id != 0 && j->new_messages != NULL)
    {
      CmacsAiSession *sess = cmacs_ai_session_lookup (j->session_id);
      if (sess != NULL)
        {
          GList *l;
          for (l = j->new_messages; l != NULL; l = l->next)
            cmacs_ai_session_append_message_obj (sess, l->data);
          cmacs_ai_session_trim (sess, cmacs_ai_tools__history_limit ());
        }
    }

  if (j->result)
    payload = list2 (intern (":text"), build_string (j->result));
  else
    /* (:error MESSAGE), plus :kind and :reset when the failure is a
     * usage limit, a 429, a lapsed login or an empty balance -- which
     * is what lets the brigade park a run until the reset instead of
     * marking it failed. */
    payload = cmacs_ai_error_payload (j->error, "tool loop failed");
  cmacs_dispatch_callback_invoke1 (j->cb_cookie, payload);
  cmacs_ai_tools_job__free (j);
  return G_SOURCE_REMOVE;
}

static gpointer
cmacs_ai_tools__worker (gpointer user)
{
  CmacsAiToolsJob *j = user;
  GMainContext *ctx;

  /* A PRIVATE main context, pushed as this thread's default for the
   * duration of the run.  Without it the whole point of the worker is
   * lost, in a way that is invisible until something blocks:
   *
   * `ai_tool_executor_run' binds its GMainLoop to the thread-default
   * context, and with none pushed that is the process-global default --
   * the very context Emacs's own loop iterates from `xg_select'.  The
   * provider's libsoup calls attach there too.  So the main thread won
   * the race to own that context, dispatched the HTTP completion, and
   * ran the model's tool calls itself, while this thread sat in
   * g_main_context_wait_internal waiting for a context it would never
   * get.  A `bash' tool running `just bootstrap' then blocked the
   * editor in wait4 for the length of a full build.
   *
   * With a private context the loop, the HTTP completion and the tool
   * calls all belong to this thread, and Emacs never touches them.  */
  ctx = g_main_context_new ();
  g_main_context_push_thread_default (ctx);

  j->result = ai_tool_executor_run_full (j->exec, j->provider,
                                         j->messages, j->system_prompt,
                                         j->max_tokens, j->cancellable,
                                         &j->new_messages, &j->error);

  g_main_context_pop_thread_default (ctx);
  g_main_context_unref (ctx);

  g_main_context_invoke (cmacs_glib_get_context (),
                         cmacs_ai_tools__main_done, j);
  return NULL;
}

DEFUN ("cmacs-ai-tools-run-async", Fcmacs_ai_tools_run_async,
       Scmacs_ai_tools_run_async, 3, 3, 0,
       doc: /* Run the multi-turn tool loop on SESSION using EXECUTOR.
CALLBACK is fired once with (:text TEXT) on success or (:error MSG) on
failure.  All current session messages are sent.

`cmacs-ai-chat-cancel' on SESSION, or freeing it, stops the run: no
further request is sent, a tool that can be stopped is, and CALLBACK gets
the (:error MSG).

The messages the run produces -- the assistant's turns and the results of
any tools it called -- are appended back onto SESSION before CALLBACK
fires, so running again on the same session continues the conversation
rather than restarting it.  The session is then trimmed to
`cmacs-ai-history-limit'.  */)
  (Lisp_Object session, Lisp_Object executor, Lisp_Object callback)
{
  CHECK_FIXNAT (session);
  CHECK_FIXNAT (executor);
  CmacsAiSession *sess = cmacs_ai_session_lookup (XFIXNUM (session));
  if (sess == NULL) error ("cmacs-ai: bad session handle");
  AiProvider *prov = cmacs_ai_session_get_provider (sess);
  if (prov == NULL) error ("cmacs-ai: session has no live client");
  cmacs_ai__executor_registry_init ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  AiToolExecutor *exec = g_hash_table_lookup (cmacs_ai__executors,
                                              GUINT_TO_POINTER (XFIXNUM (executor)));
  if (exec) g_object_ref (exec);
  g_mutex_unlock (&cmacs_ai__executor_mutex);
  if (exec == NULL) error ("cmacs-ai: bad executor handle");

  CmacsAiToolsJob *j = g_new0 (CmacsAiToolsJob, 1);
  j->exec       = exec;
  j->provider   = g_object_ref (prov);
  /* Deep-copy the message list: the session is owned by the main
   * thread; we hand a snapshot to the worker. */
  GList *snapshot = NULL;
  for (GList *l = cmacs_ai_session_get_messages (sess); l; l = l->next)
    snapshot = g_list_append (snapshot, g_object_ref (l->data));
  j->messages   = snapshot;
  j->max_tokens = 4096;
  j->session_id = XFIXNUM (session);
  j->cb_cookie  = cmacs_dispatch_callback_register (callback);
  j->cancellable = g_object_ref (cmacs_ai_session_install_cancellable (sess));
  /* For the worker, which asks before each tool. */
  cmacs_ai_tools__confirm_p ();

  GThread *t = g_thread_new ("cmacs-ai-tools", cmacs_ai_tools__worker, j);
  g_thread_unref (t);
  return Qt;
}

DEFUN ("cmacs-ai-tools-execute-into-session",
       Fcmacs_ai_tools_execute_into_session,
       Scmacs_ai_tools_execute_into_session, 5, 5, 0,
       doc: /* Execute one tool call and append a tool_result message to SESSION.
EXECUTOR is the tool-executor handle.  TOOL-NAME, TOOL-INPUT-JSON,
and TOOL-ID identify the tool_use block emitted by the model.  The
tool is executed synchronously on the calling thread; the result
text (or an error string prefixed with the failure) is appended to
SESSION's message history as a tool_result message keyed by TOOL-ID.
A tool that frees SESSION is allowed: its result is then only returned.

`cmacs-ai-tool-confirm' is obeyed: a call the user has to be asked about
is asked about here when this is called from a command, and answered as
refused, without running, when it is called from anywhere else.

Returns the result text on success or an error description (string)
on failure.  Use `cmacs-ai-chat-continue-stream' after this to ask
the model to continue with the new context.  */)
  (Lisp_Object session, Lisp_Object executor,
   Lisp_Object tool_name, Lisp_Object tool_input_json, Lisp_Object tool_id)
{
  CHECK_FIXNAT (session);
  CHECK_FIXNAT (executor);
  CHECK_STRING (tool_name);
  CHECK_STRING (tool_input_json);
  CHECK_STRING (tool_id);
  if (cmacs_ai_session_lookup (XFIXNUM (session)) == NULL)
    error ("cmacs-ai: bad session handle");
  if (cmacs_ai_tools_lookup (XFIXNUM (executor)) == NULL)
    error ("cmacs-ai: bad executor handle");

  /* Before anything is held: a question can be quit out of. */
  Lisp_Object verdict =
    cmacs_ai_tool_verdict (SSDATA (tool_name), SSDATA (tool_input_json),
                           SSDATA (tool_id),
                           !noninteractive
                           && !cmacs_dispatch_asked_from_aside_p ());
  if (STRINGP (verdict))
    {
      cmacs_ai_tools__append_result (XFIXNUM (session), SSDATA (tool_id),
                                     SSDATA (tool_name), SSDATA (verdict),
                                     TRUE);
      return verdict;
    }

  cmacs_ai__executor_registry_init ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  AiToolExecutor *exec =
    g_hash_table_lookup (cmacs_ai__executors,
                         GUINT_TO_POINTER (XFIXNUM (executor)));
  if (exec) g_object_ref (exec);
  g_mutex_unlock (&cmacs_ai__executor_mutex);
  if (exec == NULL) error ("cmacs-ai: bad executor handle");

  /* Reconstruct an AiToolUse from the plist payload. */
  g_autoptr (AiToolUse) tu = ai_tool_use_new_from_json_string (
    SSDATA (tool_id), SSDATA (tool_name), SSDATA (tool_input_json));

  g_autoptr (GError) err = NULL;
  g_autofree gchar *result = ai_tool_executor_execute (exec, tu, NULL, &err);
  g_object_unref (exec);

  gboolean is_error = (result == NULL);
  const gchar *content = result
    ? result
    : (err ? err->message : "tool execution failed");

  /* The session is looked up again, by handle: the tool can be Lisp, and
   * killing the chat buffer from it frees the session. */
  cmacs_ai_tools__append_result (XFIXNUM (session), SSDATA (tool_id),
                                 SSDATA (tool_name), content, is_error);

  return build_string (content);
}

/* ── Steering: words into a running turn ─────────────────────────
 *
 * ai-glib's AiSteerable hands text to the turn that is running, at the
 * next point the engine itself accepts input, instead of making it wait
 * to become the next turn.  The answer is a tri-state and the third
 * value is the one that matters: INDETERMINATE means "sent, and nothing
 * confirmed it", which counts as delivered because running the words
 * twice is the one mistake steering must never make.  So a caller
 * queues the words again only on `refused'.
 *
 * Threads.  ai_steerable_steer_async may be called from any thread and
 * answers in the CALLER's thread-default context.  Every caller here is
 * a DEFUN, so that is Emacs's thread -- but the tool loop being steered
 * runs on a worker with a private context (cmacs_ai_tools__worker), and
 * ai-glib hops onto it to splice the words in and hops back.  The
 * callback below therefore does no Lisp at all: it copies the answer
 * into C memory and re-posts to the cmacs context, which is the one
 * place cmacs guarantees both the Lisp thread and the
 * `waiting_for_input' guard.  A direct call would be correct today and
 * a SIGSEGV the day ai-glib answered from the worker instead.
 *
 * Lifetime.  The async user_data is a ticket number, never a struct:
 * the harness or executor being steered can be freed while the answer
 * is in flight, and a ticket that fails to look up is the benign
 * outcome.  */

typedef struct
{
  guint    harness;   /* event callback to answer on, or 0 */
  uint64_t cookie;    /* one-shot callback when HARNESS is 0 */
} CmacsAiSteerTicket;

/* Tickets by id.  Main thread only: added by cmacs_ai_steer_start,
 * removed by cmacs_ai_steer__main_done, both of which run there.  */
static GHashTable *cmacs_ai__steer_tickets = NULL;
static guint       cmacs_ai__next_steer = 1;

typedef struct
{
  guint          id;
  AiSteerResult  result;
  gchar         *reason;   /* owned; NULL when there is nothing to say */
} CmacsAiSteerDone;

static void
cmacs_ai_steer_done__free (gpointer data)
{
  CmacsAiSteerDone *d = data;

  g_free (d->reason);
  g_free (d);
}

static gboolean
cmacs_ai_steer__main_done (gpointer data)
{
  CmacsAiSteerDone *d = data;
  CmacsAiSteerTicket *t;
  Lisp_Object payload;
  guint harness;
  uint64_t cookie;

  t = (cmacs_ai__steer_tickets == NULL)
      ? NULL
      : g_hash_table_lookup (cmacs_ai__steer_tickets,
                             GUINT_TO_POINTER (d->id));
  if (t == NULL)
    return G_SOURCE_REMOVE;

  harness = t->harness;
  cookie = t->cookie;
  /* Removed before Lisp runs: the callback may steer again.  */
  g_hash_table_remove (cmacs_ai__steer_tickets, GUINT_TO_POINTER (d->id));

  /* (:steer RESULT REASON ID).  ai_steer_result_to_string is the
   * library's own spelling -- "refused", "delivered", "indeterminate"
   * -- so the symbols cannot drift from its documentation.  */
  payload = list4 (intern (":steer"),
                   intern (ai_steer_result_to_string (d->result)),
                   d->reason != NULL ? build_string (d->reason) : Qnil,
                   make_uint (d->id));

  if (harness != 0)
    cmacs_ai_harness_emit_handle (harness, payload);
  else
    cmacs_dispatch_callback_invoke1 (cookie, payload);

  return G_SOURCE_REMOVE;
}

static void
cmacs_ai_steer__on_steered (GObject *source, GAsyncResult *res,
                            gpointer user)
{
  CmacsAiSteerDone *d = g_new0 (CmacsAiSteerDone, 1);
  g_autoptr (GError) gerror = NULL;

  d->id = GPOINTER_TO_UINT (user);
  d->result = ai_steerable_steer_finish (AI_STEERABLE (source), res,
                                         &gerror);
  if (gerror != NULL)
    d->reason = g_strdup (gerror->message);

  /* No Lisp here -- see the section comment.  */
  cmacs_glib_invoke_on_main (cmacs_ai_steer__main_done, d,
                             cmacs_ai_steer_done__free);
}

guint
cmacs_ai_steer_start (gpointer target, const gchar *text,
                      guint harness, uint64_t cookie)
{
  CmacsAiSteerTicket *t;
  guint id;

  g_return_val_if_fail (AI_IS_STEERABLE (target), 0);

  if (cmacs_ai__steer_tickets == NULL)
    cmacs_ai__steer_tickets =
      g_hash_table_new_full (g_direct_hash, g_direct_equal, NULL, g_free);

  id = cmacs_ai__next_steer++;
  if (id == 0)                  /* wrapped; 0 means "no ticket" */
    id = cmacs_ai__next_steer++;

  t = g_new0 (CmacsAiSteerTicket, 1);
  t->harness = harness;
  t->cookie = cookie;
  g_hash_table_insert (cmacs_ai__steer_tickets, GUINT_TO_POINTER (id), t);

  /* turn_id NULL: whichever turn is running.  ai-glib keeps the async
   * source alive until the callback, so no ref is taken here.  */
  ai_steerable_steer_async (AI_STEERABLE (target), NULL, text, NULL,
                            cmacs_ai_steer__on_steered,
                            GUINT_TO_POINTER (id));
  return id;
}

DEFUN ("cmacs-ai-tools-steer", Fcmacs_ai_tools_steer,
       Scmacs_ai_tools_steer, 3, 3, 0,
       doc: /* Put TEXT into the tool loop running on EXECUTOR.

EXECUTOR is a tool-executor handle whose loop was started with
`cmacs-ai-tools-run-async'.  The words are spliced in at the top of the
loop's next round -- after every result of the batch of tools that just
ran, before the next request -- so nothing is interrupted and no tool
call is separated from its result.

Returns a ticket number at once.  CALLBACK is called later, on the main
thread, with one argument (:steer RESULT REASON TICKET):

  delivered      the running loop took the words.
  indeterminate  they were sent and nothing confirmed it.  Treat this
                 as delivered: the words may already be running, and
                 sending them again risks running them twice.
  refused        provably not delivered -- no loop is running, or it
                 ended first.  REASON says why; the words are still
                 yours to queue for the next turn.

REASON is a string or nil.  */)
  (Lisp_Object executor, Lisp_Object text, Lisp_Object callback)
{
  AiToolExecutor *exec;
  guint id;

  CHECK_FIXNAT (executor);
  CHECK_STRING (text);

  exec = cmacs_ai_tools_lookup (XFIXNUM (executor));
  if (exec == NULL)
    error ("cmacs-ai: bad executor handle");

  id = cmacs_ai_steer_start (exec, SSDATA (text), 0,
                             cmacs_dispatch_callback_register (callback));
  return make_uint (id);
}

/* ── Tool calls off the command loop ───────────────────────────── */

/* A chat's tool loop runs on the command loop: the stream callback
 * that sees stop=tool-use calls straight into the executor.  For a
 * `glob' or `grep' with no path that walked $HOME -- and into an sshfs
 * mount, where getdents() sleeps in the kernel -- the whole editor
 * froze, and neither C-g nor SIGKILL could reach the thread until the
 * mount was lazily unmounted.
 *
 * So the built-ins that touch the disk, a subprocess or the network run
 * on a worker thread here.  Only those: a registered callback is Lisp
 * (or the MCP bridge, whose handlers evaluate Lisp) and must stay on
 * the main thread, and `ai_tool_executor_is_builtin' is what tells the
 * two apart -- a callback that shadows a built-in's name is a callback.
 * The agent-driving built-ins (`task', `agent_*', `skill', `todo_write')
 * are left where they were; they reach brigade state that has never run
 * off the main thread.  */
static const char *const cmacs_ai_tools__offloadable[] = {
  "bash", "read", "write", "edit", "multi_edit",
  "glob", "grep", "ls", "web_fetch", "web_search", NULL
};

const char *const *
cmacs_ai_tools_offloadable (void)
{
  return cmacs_ai_tools__offloadable;
}

typedef struct
{
  guint           job_id;
  AiToolExecutor *exec;        /* owned ref */
  AiToolUse      *tool_use;    /* owned ref */
  GCancellable   *cancellable; /* owned ref */
  guint           session_id;  /* looked up again on the main thread */
  uint64_t        cb_cookie;
  gchar          *tool_id;     /* owned */
  gchar          *tool_name;   /* owned */
  gchar          *result;      /* set in worker */
  GError         *error;       /* set in worker */
} CmacsAiToolJob;

/* Live jobs by id, so `cmacs-ai-tools-cancel-job' can reach one.  Main
 * thread only: jobs are added by the DEFUN and removed in the done
 * callback, both of which run there.  */
static GHashTable *cmacs_ai__tool_jobs = NULL;
static guint       cmacs_ai__next_tool_job = 1;

static void
cmacs_ai_tool_job__free (CmacsAiToolJob *j)
{
  g_clear_object (&j->exec);
  g_clear_object (&j->tool_use);
  g_clear_object (&j->cancellable);
  g_free (j->tool_id);
  g_free (j->tool_name);
  g_free (j->result);
  if (j->error) g_error_free (j->error);
  g_free (j);
}

static gboolean
cmacs_ai_tool_job__main_done (gpointer user)
{
  CmacsAiToolJob *j = user;
  gboolean cancelled = (j->result == NULL && j->error != NULL
                        && g_error_matches (j->error, G_IO_ERROR,
                                            G_IO_ERROR_CANCELLED));
  /* A failed tool's message is read twice: by the model, as the
   * tool_result, and by the person, in the buffer.  Neither wants
   * ai-glib's machine-readable limit notice in it, so it is classified
   * once here and the cleaned text serves both.  */
  g_autofree gchar *clean = NULL;
  gint64 reset = 0;
  const gchar *limit_kind =
    (j->result == NULL && !cancelled && j->error != NULL)
    ? cmacs_ai_error_classify (j->error, &reset, &clean) : NULL;
  const gchar *content = j->result
    ? j->result
    : (cancelled ? "cancelled by the user"
       : (clean != NULL ? clean
          : (j->error ? j->error->message : "tool execution failed")));

  g_hash_table_remove (cmacs_ai__tool_jobs, GUINT_TO_POINTER (j->job_id));
  cmacs_ai_tools__append_result (j->session_id, j->tool_id, j->tool_name,
                                 content, j->result == NULL);

  /* (:text RESULT), (:error MESSAGE) or (:cancelled MESSAGE); an
   * :error that classifies also carries :kind SYMBOL :reset TIMESTAMP
   * after the message, where older callers never look.  */
  Lisp_Object kind = intern (j->result ? ":text"
                             : cancelled ? ":cancelled" : ":error");
  Lisp_Object payload = (limit_kind != NULL)
    ? list (kind, build_string (content),
            intern (":kind"), intern (limit_kind),
            intern (":reset"), reset > 0 ? make_int (reset) : Qnil)
    : list2 (kind, build_string (content));
  cmacs_dispatch_callback_invoke1 (j->cb_cookie, payload);
  cmacs_ai_tool_job__free (j);
  return G_SOURCE_REMOVE;
}

static gpointer
cmacs_ai_tool_job__worker (gpointer user)
{
  CmacsAiToolJob *j = user;
  GMainContext *ctx;

  /* A private context, for the reason `cmacs_ai_tools__worker' gives:
   * `bash' and the web tools wait on async I/O, and with no context
   * pushed that I/O lands on the process-global one Emacs iterates.  */
  ctx = g_main_context_new ();
  g_main_context_push_thread_default (ctx);
  j->result = ai_tool_executor_execute (j->exec, j->tool_use,
                                        j->cancellable, &j->error);
  g_main_context_pop_thread_default (ctx);
  g_main_context_unref (ctx);

  g_main_context_invoke (cmacs_glib_get_context (),
                         cmacs_ai_tool_job__main_done, j);
  return NULL;
}

DEFUN ("cmacs-ai-tools-execute-into-session-async",
       Fcmacs_ai_tools_execute_into_session_async,
       Scmacs_ai_tools_execute_into_session_async, 6, 6, 0,
       doc: /* Run one tool call on a worker thread, then answer it in SESSION.

Like `cmacs-ai-tools-execute-into-session', but the tool runs off the
command loop, so a slow `glob', `grep' or `bash' cannot freeze Emacs.
When it finishes, a tool_result keyed by TOOL-ID is appended to SESSION
and CALLBACK is called on the main thread with one of
  (:text RESULT)       the tool's output
  (:error MESSAGE)     the tool failed
  (:cancelled MESSAGE) `cmacs-ai-tools-cancel-job' stopped it
In every case SESSION gets a tool_result, so the model's request stays
answerable.

Only EXECUTOR's own built-in filesystem, shell and web tools are run
this way.  For any other tool -- one registered from Lisp, or bridged
from MCP, which must run on the main thread -- and for a call that
`cmacs-ai-tool-confirm' has not approved, this returns nil and does
nothing; use `cmacs-ai-tools-execute-into-session' for it.
Otherwise returns a job id for `cmacs-ai-tools-cancel-job'.  */)
  (Lisp_Object session, Lisp_Object executor, Lisp_Object tool_name,
   Lisp_Object tool_input_json, Lisp_Object tool_id, Lisp_Object callback)
{
  CHECK_FIXNAT (session);
  CHECK_FIXNAT (executor);
  CHECK_STRING (tool_name);
  CHECK_STRING (tool_input_json);
  CHECK_STRING (tool_id);
  if (cmacs_ai_session_lookup (XFIXNUM (session)) == NULL)
    error ("cmacs-ai: bad session handle");
  cmacs_ai__executor_registry_init ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  AiToolExecutor *exec =
    g_hash_table_lookup (cmacs_ai__executors,
                         GUINT_TO_POINTER (XFIXNUM (executor)));
  if (exec) g_object_ref (exec);
  g_mutex_unlock (&cmacs_ai__executor_mutex);
  if (exec == NULL) error ("cmacs-ai: bad executor handle");

  /* Built-in, and one of the ones that is safe off the main thread.  */
  gboolean offload = FALSE;
  if (ai_tool_executor_is_builtin (exec, SSDATA (tool_name)))
    for (const char *const *n = cmacs_ai_tools__offloadable; *n; n++)
      if (strcmp (*n, SSDATA (tool_name)) == 0)
        {
          offload = TRUE;
          break;
        }
  if (offload
      && !EQ (cmacs_ai_tool_verdict (SSDATA (tool_name),
                                     SSDATA (tool_input_json),
                                     SSDATA (tool_id), false), Qt))
    offload = FALSE;
  if (!offload)
    {
      g_object_unref (exec);
      return Qnil;
    }

  if (cmacs_ai__tool_jobs == NULL)
    cmacs_ai__tool_jobs = g_hash_table_new (g_direct_hash, g_direct_equal);

  CmacsAiToolJob *j = g_new0 (CmacsAiToolJob, 1);
  /* Zero is never an id, even after the counter wraps.  */
  if (cmacs_ai__next_tool_job == 0)
    cmacs_ai__next_tool_job = 1;
  j->job_id      = cmacs_ai__next_tool_job++;
  j->exec        = exec;
  j->tool_use    = ai_tool_use_new_from_json_string (SSDATA (tool_id),
                                                     SSDATA (tool_name),
                                                     SSDATA (tool_input_json));
  j->cancellable = g_cancellable_new ();
  j->session_id  = XFIXNUM (session);
  j->cb_cookie   = cmacs_dispatch_callback_register (callback);
  j->tool_id     = g_strdup (SSDATA (tool_id));
  j->tool_name   = g_strdup (SSDATA (tool_name));
  g_hash_table_insert (cmacs_ai__tool_jobs, GUINT_TO_POINTER (j->job_id), j);

  GThread *t = g_thread_new ("cmacs-ai-tool", cmacs_ai_tool_job__worker, j);
  g_thread_unref (t);
  return make_fixnum (j->job_id);
}

DEFUN ("cmacs-ai-tools-cancel-job", Fcmacs_ai_tools_cancel_job,
       Scmacs_ai_tools_cancel_job, 1, 1, 0,
       doc: /* Ask the tool call JOB to stop.

JOB is an id from `cmacs-ai-tools-execute-into-session-async'.  `glob'
and `grep' stop at the next directory entry and `bash' kills its
command; the job's callback then runs with (:cancelled ...).  Returns t
if JOB was still running, nil if it had already finished.  */)
  (Lisp_Object job)
{
  CHECK_FIXNAT (job);
  CmacsAiToolJob *j = cmacs_ai__tool_jobs
    ? g_hash_table_lookup (cmacs_ai__tool_jobs, GUINT_TO_POINTER (XFIXNUM (job)))
    : NULL;
  if (j == NULL)
    return Qnil;
  g_cancellable_cancel (j->cancellable);
  return Qt;
}

DEFUN ("cmacs-ai-tools-skip-into-session",
       Fcmacs_ai_tools_skip_into_session,
       Scmacs_ai_tools_skip_into_session, 4, 5, 0,
       doc: /* Answer a tool call in SESSION without running it.

Appends an error tool_result for TOOL-ID / TOOL-NAME whose text is
REASON.  For the calls still queued when the user cancels a turn: the
model asked for them, and a provider rejects the next request on a
session that leaves a tool call unanswered.  Returns nil.

Non-nil OK means the call did succeed, elsewhere, and REASON is its
result: for a tool whose work Lisp does without blocking.  */)
  (Lisp_Object session, Lisp_Object tool_name, Lisp_Object tool_id,
   Lisp_Object reason, Lisp_Object ok)
{
  CHECK_FIXNAT (session);
  CHECK_STRING (tool_name);
  CHECK_STRING (tool_id);
  CHECK_STRING (reason);
  cmacs_ai_tools__append_result (XFIXNUM (session), SSDATA (tool_id),
                                 SSDATA (tool_name), SSDATA (reason),
                                 NILP (ok));
  return Qnil;
}

#ifdef HAVE_CMACS_MCP
/* Lisp list of regexp strings -> GPtrArray<const gchar *>.
 * The returned array does NOT own its strings; the caller must keep
 * the Lisp list alive for the duration of the use. */
static GPtrArray *
cmacs_ai__lisp_regex_list (Lisp_Object lst)
{
  if (NILP (lst)) return NULL;
  GPtrArray *out = g_ptr_array_new ();
  Lisp_Object tail = lst;
  FOR_EACH_TAIL_SAFE (tail)
    {
      Lisp_Object s = XCAR (tail);
      if (STRINGP (s))
        g_ptr_array_add (out, SSDATA (s));
    }
  return out;
}

DEFUN ("cmacs-ai-tools-register-mcp-bridge",
       Fcmacs_ai_tools_register_mcp_bridge,
       Scmacs_ai_tools_register_mcp_bridge, 1, 4, 0,
       doc: /* Register cmacs MCP tools on EXECUTOR as ai-glib tool callbacks.

Enumerates the tools registered on cmacs's process-lifetime internal
McpServer (see `cmacs_mcp_get_internal_server') and adds each one that
passes the filters as a custom AiToolCallback on EXECUTOR.  When the
model invokes one of these tools, the callback routes back through
`mcp_server_invoke_tool', running the SAME handler an external MCP
client would hit.

ALLOWLIST is a list of regexp strings; a tool is kept iff some regex
matches its name (nil/omitted means match all).  DENYLIST is similar;
\"\\\\`ai_\" is always implicitly added to prevent AI-driving-AI
recursion.  READONLY-ONLY = t restricts to tools flagged with the
MCP read-only hint.

Returns the integer count of tools successfully registered.  */)
  (Lisp_Object executor, Lisp_Object allowlist,
   Lisp_Object denylist, Lisp_Object readonly_only)
{
  CHECK_FIXNAT (executor);
  cmacs_ai__executor_registry_init ();
  g_mutex_lock (&cmacs_ai__executor_mutex);
  AiToolExecutor *exec =
    g_hash_table_lookup (cmacs_ai__executors,
                         GUINT_TO_POINTER (XFIXNUM (executor)));
  if (exec) g_object_ref (exec);
  g_mutex_unlock (&cmacs_ai__executor_mutex);
  if (exec == NULL) error ("cmacs-ai: bad executor handle");

  McpServer *server = cmacs_mcp_get_internal_server ();
  if (server == NULL)
    {
      g_object_unref (exec);
      error ("cmacs-ai: cmacs-mcp internal server not initialised");
    }

  g_autoptr (GPtrArray) allow = cmacs_ai__lisp_regex_list (allowlist);
  g_autoptr (GPtrArray) deny  = cmacs_ai__lisp_regex_list (denylist);
  guint n = cmacs_ai_mcp_bridge_register_tools (exec, server,
                                                allow, deny,
                                                !NILP (readonly_only));
  g_object_unref (exec);
  return make_fixnum (n);
}
#endif /* HAVE_CMACS_MCP */

DEFUN ("cmacs-ai-tools-apply-enabled", Fcmacs_ai_tools_apply_enabled,
       Scmacs_ai_tools_apply_enabled, 1, 1, 0,
       doc: /* Take off EXECUTOR the built-ins `cmacs-ai-enabled-tools' omits.
Every new executor starts that way; this is for one whose buffer has
changed the option since.  It only removes: a tool named again comes back
with the next executor.  Returns nil.  */)
  (Lisp_Object executor)
{
  CHECK_FIXNAT (executor);
  AiToolExecutor *exec = cmacs_ai_tools_lookup (XFIXNUM (executor));
  if (exec == NULL) error ("cmacs-ai: bad executor handle");
  cmacs_ai_tools_apply_enabled (exec);
  return Qnil;
}

DEFUN ("cmacs-ai-tools-mcp-read-only-p", Fcmacs_ai_tools_mcp_read_only_p,
       Scmacs_ai_tools_mcp_read_only_p, 1, 1, 0,
       doc: /* Return t if cmacs's MCP tool NAME says it changes nothing.
Nil for one that does not say so, and for a name that is no MCP tool.  */)
  (Lisp_Object name)
{
  Lisp_Object found = Qnil;

  CHECK_STRING (name);
#ifdef HAVE_CMACS_MCP
  McpServer *server = cmacs_mcp_get_internal_server ();
  GList *tools = server != NULL ? mcp_server_list_tools (server) : NULL;

  for (GList *l = tools; l != NULL; l = l->next)
    if (g_strcmp0 (mcp_tool_get_name (l->data), SSDATA (name)) == 0)
      {
        if (mcp_tool_get_read_only_hint (l->data))
          found = Qt;
        break;
      }
  g_list_free_full (tools, g_object_unref);
#endif
  return found;
}

/* ── web_search provider wiring ─────────────────────────────────── */

DEFUN ("cmacs-ai-tools-set-working-directory",
       Fcmacs_ai_tools_set_working_directory,
       Scmacs_ai_tools_set_working_directory, 2, 2, 0,
       doc: /* Run EXECUTOR\'s built-in tools in DIRECTORY.

The built-in tools -- bash, read, write, edit, glob, grep, ls -- resolve
relative paths against DIRECTORY and run commands there.  A nil
DIRECTORY restores the default, which is the directory Emacs itself is
in: whatever buffer you last visited a file from, which is almost never
what an agent meant by "src/main.c".

An absolute path from the model is always used as given.  Returns t.  */)
  (Lisp_Object executor, Lisp_Object directory)
{
  CHECK_FIXNAT (executor);
  if (!NILP (directory))
    CHECK_STRING (directory);

  AiToolExecutor *exec = cmacs_ai_tools_lookup (XFIXNUM (executor));
  if (exec == NULL) error ("cmacs-ai: bad executor handle");

  if (NILP (directory))
    ai_tool_executor_set_working_directory (exec, NULL);
  else
    {
      /* ENCODE_FILE, not SSDATA: a directory name is a file name, and
       * the subprocess wants it in the filesystem\'s encoding. */
      Lisp_Object encoded = ENCODE_FILE (Fexpand_file_name (directory, Qnil));
      ai_tool_executor_set_working_directory (exec, SSDATA (encoded));
    }
  return Qt;
}

DEFUN ("cmacs-ai-tools-set-search-provider",
       Fcmacs_ai_tools_set_search_provider,
       Scmacs_ai_tools_set_search_provider, 2, 4, 0,
       doc: /* Enable the web_search tool on EXECUTOR using PROVIDER.

PROVIDER is one of the symbols `auto', `libresearch', `brave', `bing',
or `duckduckgo'.

`auto' is ai-glib's own choice from the environment: a libresearch
server when LIBRESEARCH_URL is set (with LIBRESEARCH_TOKEN as its
bearer token), else Brave when BRAVE_API_KEY is set, else Bing when
BING_API_KEY is set, else the keyless DuckDuckGo backend (best-effort,
no SLA).  Setting LIBRESEARCH_URL therefore changes what `auto' means.

`libresearch' is a libresearchd server (self-hosted metasearch).
ENDPOINT is its base URL; nil falls back to LIBRESEARCH_URL and then
to ai-glib's default, http://127.0.0.1:8087.  API-KEY is the server's
bearer token; nil falls back to LIBRESEARCH_TOKEN, and a server that
wants none needs neither.  Nothing is contacted here, so an unreachable
server shows up as a failing search, not as an error from this call.

`brave' and `bing' require an API key: the optional API-KEY string, or
else the BRAVE_API_KEY / BING_API_KEY environment variable.
`duckduckgo' needs no key.  ENDPOINT is ignored by every provider but
`libresearch'.

Registers ai-glib's web_search tool on EXECUTOR so the model can use
it -- and, when it asks, the tool's count/freshness/safesearch/
country/language/site/fetch_content options.  Returns t, or signals
an error when a keyed provider has no key or PROVIDER is unknown.

Lisp callers normally go through `cmacs-ai-set-search-provider', which
reads `cmacs-ai-libresearch-url' and the auth-source token first.  */)
  (Lisp_Object executor, Lisp_Object provider, Lisp_Object api_key,
   Lisp_Object endpoint)
{
  CHECK_FIXNAT (executor);
  CHECK_SYMBOL (provider);
  if (!NILP (api_key))
    CHECK_STRING (api_key);
  if (!NILP (endpoint))
    CHECK_STRING (endpoint);

  AiToolExecutor *exec = cmacs_ai_tools_lookup (XFIXNUM (executor));
  if (exec == NULL) error ("cmacs-ai: bad executor handle");

  AiSearchProvider *sp = NULL;

  if (EQ (provider, intern ("auto")))
    {
      g_autoptr (GError) err = NULL;
      sp = ai_search_provider_new_default (&err);
      if (sp == NULL)
        error ("cmacs-ai: search provider unavailable: %s",
               err ? err->message : "unknown");
    }
  else if (EQ (provider, intern ("libresearch")))
    {
      const gchar *url = !NILP (endpoint) && SCHARS (endpoint) > 0
                         ? SSDATA (endpoint) : g_getenv ("LIBRESEARCH_URL");
      const gchar *key = !NILP (api_key) ? SSDATA (api_key)
                                         : g_getenv ("LIBRESEARCH_TOKEN");

      /* NULL or empty means ai-glib's AI_LIBRESEARCH_DEFAULT_ENDPOINT;
       * an empty token means "send no Authorization header".  */
      sp = AI_SEARCH_PROVIDER (ai_libresearch_search_new (
             url, (key != NULL && *key != '\0') ? key : NULL));
    }
  else if (EQ (provider, intern ("duckduckgo")))
    {
      sp = AI_SEARCH_PROVIDER (ai_duckduckgo_search_new ());
    }
  else if (EQ (provider, intern ("brave")) || EQ (provider, intern ("bing")))
    {
      gboolean     is_brave = EQ (provider, intern ("brave"));
      const gchar *envvar   = is_brave ? "BRAVE_API_KEY" : "BING_API_KEY";
      const gchar *key      = !NILP (api_key) ? SSDATA (api_key)
                                              : g_getenv (envvar);
      if (key == NULL || *key == '\0')
        error ("cmacs-ai: %s search needs an API key (set %s)",
               is_brave ? "Brave" : "Bing", envvar);
      sp = is_brave
           ? AI_SEARCH_PROVIDER (ai_brave_search_new (key))
           : AI_SEARCH_PROVIDER (ai_bing_search_new (key));
    }
  else
    error ("cmacs-ai: unknown search provider `%s'",
           SSDATA (SYMBOL_NAME (provider)));

  if (sp == NULL)
    error ("cmacs-ai: failed to create search provider");

  ai_tool_executor_set_search_provider (exec, sp);
  /* ai-glib has no getter, and the harness runs the search on a second
   * executor. */
  g_object_set_data_full (G_OBJECT (exec), CMACS_AI_SEARCH_KEY,
                          g_object_ref (sp), g_object_unref);
  g_object_unref (sp);   /* the executor took its own ref */
  return Qt;
}

DEFUN ("cmacs-ai-tools-list", Fcmacs_ai_tools_list,
       Scmacs_ai_tools_list, 1, 1, 0,
       doc: /* Return the list of tool-name strings advertised by EXECUTOR.

Includes ai-glib's built-ins (bash, read, write, edit, glob, grep,
ls, web_fetch), web_search once a search provider has been set via
`cmacs-ai-tools-set-search-provider', any custom tools registered
with `cmacs-ai-tools-register', and bridged MCP tools.  */)
  (Lisp_Object executor)
{
  CHECK_FIXNAT (executor);
  AiToolExecutor *exec = cmacs_ai_tools_lookup (XFIXNUM (executor));
  if (exec == NULL) error ("cmacs-ai: bad executor handle");

  Lisp_Object names = Qnil;
  for (GList *l = ai_tool_executor_get_tools (exec); l != NULL; l = l->next)
    {
      const gchar *n = ai_tool_get_name ((AiTool *) l->data);
      if (n != NULL)
        names = Fcons (build_string (n), names);
    }
  return Fnreverse (names);
}

void syms_of_cmacs_ai_tools_defuns (void);
void
syms_of_cmacs_ai_tools_defuns (void)
{
  Vcmacs_ai__tool_callbacks = Qnil;
  staticpro (&Vcmacs_ai__tool_callbacks);

  DEFVAR_INT ("cmacs-ai-tool-call-timeout", cmacs_ai_tool_call_timeout,
	      doc: /* Seconds a background tool loop waits for the Emacs main thread.

An in-process agent runs its tool loop on a worker thread, but an Elisp
tool has to run where Lisp lives, so the worker hands the call to the
main thread and waits for the answer.  The main thread picks it up from
its GLib dispatch, which happens whenever Emacs reaches the event loop --
so in practice this is immediate.

If it does not, the agent gets a timeout error for that one tool call
rather than the worker parking forever.  Raise it if you have Elisp tools
that legitimately take minutes.  */);
  cmacs_ai_tool_call_timeout = 120;

  DEFVAR_INT ("cmacs-ai-history-limit", cmacs_ai_history_limit,
	      doc: /* Most messages a session keeps before the oldest are dropped.

Every turn re-sends the whole session, so a conversation that runs for
dozens of turns costs quadratically in the number of turns -- and does it
quietly, because nothing about a long conversation looks different from a
short one until the bill arrives.

Trimming takes from the oldest end, which is both the part the model is
least likely to still need and the only part it is safe to lose: an
agent's standing instructions live in the system prompt, not in this
list, so they are never what gets dropped.

Zero or negative keeps everything, which is the right setting only if you
are watching the cost yourself.  */);
  cmacs_ai_history_limit = 200;

  defsubr (&Scmacs_ai_tools_new);
  defsubr (&Scmacs_ai_tools_free);
  defsubr (&Scmacs_ai_tools_register);
  defsubr (&Scmacs_ai_tools_run_async);
  defsubr (&Scmacs_ai_tools_steer);
  defsubr (&Scmacs_ai_tools_callback);
  defsubr (&Scmacs_ai_tools_execute_into_session);
  defsubr (&Scmacs_ai_tools_execute_into_session_async);
  defsubr (&Scmacs_ai_tools_cancel_job);
  defsubr (&Scmacs_ai_tools_skip_into_session);
  defsubr (&Scmacs_ai_tools_set_search_provider);
  defsubr (&Scmacs_ai_tools_set_working_directory);
  defsubr (&Scmacs_ai_tools_list);
  defsubr (&Scmacs_ai_tools_apply_enabled);
  defsubr (&Scmacs_ai_tools_mcp_read_only_p);
#ifdef HAVE_CMACS_MCP
  defsubr (&Scmacs_ai_tools_register_mcp_bridge);
#endif
}

#endif /* HAVE_CMACS_AI */
