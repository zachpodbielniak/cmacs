/* cmacs-ai-harness.c --- ai-glib's agentic harness in an Emacs buffer.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * ai-glib's view layer models a session as an AiTranscript: an ordered,
 * observable list of AiViewBlock, each of which renders to text plus a
 * list of style spans.  An ncurses frontend (ai-tui) and this one both
 * consume that and neither knows what a tool is.  See
 * deps/ai-glib/docs/transcript.org, which carries the recipe this file
 * implements.
 *
 * Why a C bridge rather than driving it from Elisp over cmacs-gi, which
 * is what the library's own documentation shows: cmacs-gi skips
 * out-parameters entirely and has no signal support.  The harness needs
 * both -- ai_rendered_text_get_span() and
 * ai_completion_result_get_item_fields() are out-parameter APIs *because*
 * a plain struct behind a pointer does not survive g-ir-scanner, and
 * ::block-changed is what makes streaming appear at all.  Teaching
 * cmacs-gi those two things is worth doing and is a bigger, riskier
 * change to a subsystem everything else already depends on.
 *
 * The shape follows cmacs-ai-stream.c exactly, because the two hazards
 * are the same:
 *
 *  - Lisp callbacks live in a staticpro'd hash table keyed by handle,
 *    never in the C context struct.  A Lisp_Object in GLib-allocated
 *    memory is invisible to the garbage collector.
 *  - Every call into Lisp goes through cmacs_dispatch_safe_call*, which
 *    clears `waiting_for_input' around the call.  Signalling an error
 *    while that flag is set aborts the editor.
 *
 * Handles are integers rather than Lisp objects wrapping pointers, for
 * the same reason the rest of cmacs-ai uses them: a stale handle is an
 * error message, a stale pointer is a crash.
 */

#include <config.h>

#ifdef HAVE_CMACS_AI

#include "lisp.h"
#include "coding.h"   /* ENCODE_FILE / DECODE_FILE for the working dir */
#include "cmacs-ai.h"
#include "cmacs-eval-dispatch.h"

#include <ai-glib.h>
#include <glib.h>

/* ── Staticpro'd callback table ─────────────────────────────────── */

static Lisp_Object Vcmacs_ai__harness_callbacks;   /* hash: int -> callback */

static void
cmacs_ai_harness__callbacks_init (void)
{
  if (!NILP (Vcmacs_ai__harness_callbacks)) return;
  Vcmacs_ai__harness_callbacks =
    CALLN (Fmake_hash_table, QCtest, Qeql);
}

static Lisp_Object
cmacs_ai_harness__callback_lookup (guint handle)
{
  cmacs_ai_harness__callbacks_init ();
  return Fgethash (make_uint (handle),
                   Vcmacs_ai__harness_callbacks, Qnil);
}

static void
cmacs_ai_harness__callback_drop (guint handle)
{
  if (NILP (Vcmacs_ai__harness_callbacks)) return;
  Fremhash (make_uint (handle), Vcmacs_ai__harness_callbacks);
}

/* ── Per-harness context (C heap; no Lisp_Objects here) ─────────── */

typedef struct
{
  guint                 handle;
  AiConversation       *conversation;    /* owned */
  AiResourceRegistry   *registry;        /* owned, may be NULL */
  AiCommandSet         *commands;        /* owned, may be NULL */
  AiCompletionContext  *completion;      /* owned, may be NULL */

  guint                 executor_handle;   /* 0 until asked for */

  /* The provider symbol's name the session was built from, or NULL for
   * the configured default: a fork builds its own provider from it, so
   * a named endpoint or account is the same in the branch. */
  gchar                *provider_name;

  gulong                sig_items;
  gulong                sig_block;
  gulong                sig_busy;
  gulong                sig_activity;
} CmacsAiHarness;

static GHashTable *cmacs_ai__harnesses;      /* guint -> CmacsAiHarness* */
static guint       cmacs_ai__next_harness = 1;

/* Defined with the signal handlers it mirrors, below. */
static void cmacs_ai_harness__disconnect_signals (CmacsAiHarness *h);

static void
cmacs_ai_harness__free (gpointer data)
{
  CmacsAiHarness *h = data;

  if (h == NULL) return;

  /* Before the conversation goes, since dropping the handle forgets
   * this harness's custom-tool closures and the conversation owns the
   * executor those were registered on.  Skipping it roots one Lisp
   * closure per custom tool for the life of the process. */
  if (h->executor_handle != 0)
    {
      cmacs_ai_tools_drop (h->executor_handle);
      h->executor_handle = 0;
    }

  cmacs_ai_harness__disconnect_signals (h);

  cmacs_ai_harness__callback_drop (h->handle);

  g_clear_object (&h->completion);
  g_clear_object (&h->commands);
  g_clear_object (&h->registry);
  g_clear_object (&h->conversation);
  g_free (h->provider_name);
  g_free (h);
}

/* ── Tools off Emacs's thread ───────────────────────────────────────
 *
 * ai-glib's asynchronous tool loop calls a tool where the model's reply
 * arrives, which is this process's main thread: a `bash' that ran for a
 * minute, or a `grep' over a dead mount, stopped the editor for as long,
 * with C-c C-k unread, and under `emacs --gowl' everything Emacs does
 * for the desktop with it.
 *
 * The loop itself cannot be told to do otherwise, so it is given a
 * provider that has already done the work.  CmacsAiRelay stands between
 * the loop and an HTTP client.  It passes every request on, and when a
 * reply asks for tools it runs them -- in the model's order, the
 * built-ins on a worker thread -- before handing the reply over.  Each
 * answer travels on its AiToolUse (cmacs_ai_tool_use_set_answer), so the
 * loop, reaching the call, gets it at once.
 *
 * On the worker the built-in runs in a tool loop of its own, because
 * that is the only way ai-glib gives a tool the provider it may need
 * (`task' runs an agent on it, `web_fetch' summarizes with it).  A relay
 * is that loop's provider too: it opens with a reply that asks for the
 * one call, then ends.  */

typedef struct
{
  GObject          parent_instance;
  GObject         *real;        /* owned: the client that talks */
  AiToolExecutor  *exec;        /* borrowed: whose requests are the loop's.
                                 * Whoever holds this relay holds it.  */
  guint            handle;      /* the harness, for its questions */
  guint            turns;       /* replies this turn, as ai-glib counts */
  GHashTable      *overrides;   /* owned: built-ins answered by us */
  gulong           event_id;
  AiToolUse       *script;      /* owned; on a worker, the call to make */
  gboolean         served;      /* SCRIPT has been handed out */
} CmacsAiRelay;

typedef struct { GObjectClass parent_class; } CmacsAiRelayClass;

/* ai-glib's MAX_TURNS: past it the loop reports an error instead of
 * running what the reply asks for, so neither may this.  */
#define CMACS_AI_TURN_LIMIT 20

static GType cmacs_ai_relay_get_type (void);
#define CMACS_TYPE_AI_RELAY (cmacs_ai_relay_get_type ())
#define CMACS_AI_RELAY(o) \
  (G_TYPE_CHECK_INSTANCE_CAST ((o), CMACS_TYPE_AI_RELAY, CmacsAiRelay))
#define CMACS_IS_AI_RELAY(o) \
  (G_TYPE_CHECK_INSTANCE_TYPE ((o), CMACS_TYPE_AI_RELAY))

static void cmacs_ai_relay_provider_init (AiProviderInterface *iface);
static void cmacs_ai_relay_streamable_init (AiStreamableInterface *iface);

static void
cmacs_ai_relay_event_source_init (AiEventSourceInterface *iface)
{
  (void) iface;
}

G_DEFINE_TYPE_WITH_CODE (CmacsAiRelay, cmacs_ai_relay, G_TYPE_OBJECT,
  G_IMPLEMENT_INTERFACE (AI_TYPE_PROVIDER, cmacs_ai_relay_provider_init)
  G_IMPLEMENT_INTERFACE (AI_TYPE_STREAMABLE, cmacs_ai_relay_streamable_init)
  G_IMPLEMENT_INTERFACE (AI_TYPE_EVENT_SOURCE,
                         cmacs_ai_relay_event_source_init))

static void
cmacs_ai_relay_finalize (GObject *object)
{
  CmacsAiRelay *self = CMACS_AI_RELAY (object);

  if (self->event_id != 0)
    g_signal_handler_disconnect (self->real, self->event_id);
  g_clear_object (&self->real);
  g_clear_object (&self->script);
  g_clear_pointer (&self->overrides, g_hash_table_unref);
  G_OBJECT_CLASS (cmacs_ai_relay_parent_class)->finalize (object);
}

static void
cmacs_ai_relay_class_init (CmacsAiRelayClass *klass)
{
  G_OBJECT_CLASS (klass)->finalize = cmacs_ai_relay_finalize;
}

static void
cmacs_ai_relay_init (CmacsAiRelay *self)
{
  self->overrides = g_hash_table_new_full (g_str_hash, g_str_equal,
                                           g_free, NULL);
}

/* The client's own narration.  Only from the main thread: a subagent
 * uses the same client on a worker, and what listens here draws.  */
static void
cmacs_ai_relay__on_event (AiEventSource *source, AiEvent *event,
                          gpointer user_data)
{
  (void) source;
  if (g_thread_self () == cmacs_ai__main_gthread)
    ai_event_source_emit (AI_EVENT_SOURCE (user_data), event);
}

/* What a harness gives its conversation in place of PROV: PROV itself
 * for a CLI, whose tools run in its own process.  Transfer full.  */
static GObject *
cmacs_ai_relay_wrap (GObject *prov)
{
  CmacsAiRelay *self;

  if (AI_IS_CLI_CLIENT (prov) || CMACS_IS_AI_RELAY (prov))
    return g_object_ref (prov);
  self = g_object_new (CMACS_TYPE_AI_RELAY, NULL);
  self->real = g_object_ref (prov);
  if (AI_IS_EVENT_SOURCE (prov))
    self->event_id = g_signal_connect (prov, "event",
                                       G_CALLBACK (cmacs_ai_relay__on_event),
                                       self);
  return G_OBJECT (self);
}

/* ── One tool on a worker ─────────────────────────────────────────── */

typedef struct
{
  AiToolExecutor *exec;       /* owned: a private one */
  CmacsAiRelay   *relay;      /* owned: scripted with the call */
  AiToolUse      *tool_use;   /* owned */
  gchar          *directory;  /* owned, may be NULL */
  gboolean        subagent;
  gchar          *text;       /* out, owned */
  gboolean        is_error;
} CmacsAiToolWork;

static void
cmacs_ai_tool_work__free (gpointer data)
{
  CmacsAiToolWork *w = data;

  g_clear_object (&w->exec);
  g_clear_object (&w->relay);
  g_clear_object (&w->tool_use);
  g_free (w->directory);
  g_free (w->text);
  g_free (w);
}

/* EXEC's built-in NAME, ready to be called by TOOL_USE off this thread. */
static CmacsAiToolWork *
cmacs_ai_tool_work__new (AiToolExecutor *exec, GObject *real,
                         AiToolUse *tool_use)
{
  CmacsAiToolWork *w = g_new0 (CmacsAiToolWork, 1);
  AiSearchProvider *search = g_object_get_data (G_OBJECT (exec),
                                                CMACS_AI_SEARCH_KEY);

  /* Not cmacs_ai_tools_new_default: what may run has been decided. */
  w->exec = ai_tool_executor_new ();
  w->tool_use = g_object_ref (tool_use);
  w->directory = g_strdup (ai_tool_executor_get_working_directory (exec));
  w->subagent = g_strcmp0 (ai_tool_use_get_name (tool_use), "task") == 0;
  ai_tool_executor_set_working_directory (w->exec, w->directory);
  if (search != NULL)
    ai_tool_executor_set_search_provider (w->exec, search);
  w->relay = g_object_new (CMACS_TYPE_AI_RELAY, NULL);
  w->relay->real = g_object_ref (real);
  w->relay->exec = w->exec;
  w->relay->script = g_object_ref (tool_use);
  return w;
}

/* Run W, on whatever thread this is. */
static void
cmacs_ai_tool_work__run (CmacsAiToolWork *w, GCancellable *cancellable)
{
  GMainContext *ctx = g_main_context_new ();
  AiMessage *opening = ai_message_new_user ("Run the tool.");
  GList *messages = g_list_append (NULL, opening);
  GList *produced = NULL;
  g_autoptr (GError) gerror = NULL;
  g_autofree gchar *end = NULL;

  /* A private context, for the reason `cmacs_ai_tools__worker' gives. */
  g_main_context_push_thread_default (ctx);
  if (w->subagent)
    {
      /* One of its own: the harness's is read by completion meanwhile. */
      g_autoptr (AiResourceRegistry) registry = ai_resource_registry_new ();

      if (w->directory != NULL)
        ai_resource_registry_set_working_directory (registry, w->directory);
      ai_resource_registry_scan (registry);
      ai_tool_executor_set_resource_registry (w->exec, registry);
    }
  end = ai_tool_executor_run_full (w->exec, AI_PROVIDER (w->relay), messages,
                                   NULL, 0, cancellable, &produced, &gerror);
  for (GList *l = produced; l != NULL && w->text == NULL; l = l->next)
    for (GList *b = ai_message_get_content_blocks (l->data); b != NULL;
         b = b->next)
      if (AI_IS_TOOL_RESULT (b->data))
        {
          const gchar *text = ai_tool_result_get_content (b->data);

          w->is_error = ai_tool_result_get_is_error (b->data);
          /* The harness's own loop says it again. */
          if (w->is_error && text != NULL && g_str_has_prefix (text, "Error: "))
            text += strlen ("Error: ");
          w->text = g_strdup (text != NULL ? text : "");
          break;
        }
  if (w->text == NULL)
    {
      w->is_error = TRUE;
      w->text = g_strdup (gerror != NULL ? gerror->message
                          : "tool execution failed");
    }
  g_list_free_full (produced, g_object_unref);
  g_list_free (messages);
  g_object_unref (opening);
  g_main_context_pop_thread_default (ctx);
  g_main_context_unref (ctx);
}

/* ── The built-ins the relay answers ──────────────────────────────── */

typedef struct
{
  GHashTable *names;    /* owned ref: the relay's overrides */
  gchar      *name;     /* owned */
} CmacsAiOverride;

/* Also when Lisp registers its own tool of that name, which is then the
 * one to run.  */
static void
cmacs_ai_override__free (gpointer data)
{
  CmacsAiOverride *o = data;

  g_hash_table_remove (o->names, o->name);
  g_hash_table_unref (o->names);
  g_free (o->name);
  g_free (o);
}

static gchar *
cmacs_ai_relay__on_tool (AiToolUse *tool_use, GCancellable *cancellable,
                         GError **error, gpointer user_data)
{
  gchar *result = NULL;

  (void) cancellable;
  (void) user_data;
  if (!cmacs_ai_tool_use_get_answer (tool_use, &result, error))
    /* The relay answers every call it lets through, so this is a call
     * made around it.  Refused: running it here would be on Emacs's
     * thread, and nobody has asked whether it may.  */
    g_set_error_literal (error, AI_ERROR, AI_ERROR_TOOL_ERROR,
                         "this tool can only be called by the model");
  return result;
}

/* Take over EXEC's slow built-ins.  At each request, because web_search
 * arrives when a search backend is set.  */
static void
cmacs_ai_relay__override (CmacsAiRelay *self, AiToolExecutor *exec)
{
  const char *const *slow = cmacs_ai_tools_offloadable ();

  for (GList *l = ai_tool_executor_get_tools (exec); l != NULL; l = l->next)
    {
      const gchar *name = ai_tool_get_name (l->data);
      g_autoptr (AiTool) tool = NULL;
      CmacsAiOverride *o;

      if (name == NULL || !ai_tool_executor_is_builtin (exec, name)
          || (strcmp (name, "task") != 0
              && !g_strv_contains ((const gchar *const *) slow, name)))
        continue;
      /* Registering drops the list's reference before taking its own. */
      tool = g_object_ref (l->data);
      o = g_new0 (CmacsAiOverride, 1);
      o->names = g_hash_table_ref (self->overrides);
      o->name = g_strdup (name);
      ai_tool_executor_register_callback (exec, tool, cmacs_ai_relay__on_tool,
                                          o, cmacs_ai_override__free);
      g_hash_table_add (self->overrides, g_strdup (o->name));
    }
}

/* ── A reply's tools, one after another ───────────────────────────── */

typedef struct
{
  CmacsAiRelay   *relay;        /* owned */
  AiToolExecutor *exec;         /* owned */
  AiResponse     *response;     /* owned; owns the calls */
  GTask          *task;         /* owned: the loop's request */
  GList          *uses;         /* owned container */
  GList          *next;         /* in USES */
  gboolean        approved;     /* NEXT may run */
  guint           ticket;       /* non-zero while the user is asked */
} CmacsAiPrerun;

/* Questions with the user, by ticket: a number that no longer looks
 * anything up is all an answer that comes too late amounts to.  Main
 * thread only.  */
static GHashTable *cmacs_ai__questions;
static guint       cmacs_ai__next_question = 1;

static void
cmacs_ai_prerun__free (CmacsAiPrerun *p)
{
  if (p->ticket != 0)
    g_hash_table_remove (cmacs_ai__questions, GUINT_TO_POINTER (p->ticket));
  g_list_free (p->uses);
  g_clear_object (&p->task);
  g_clear_object (&p->response);
  g_clear_object (&p->exec);
  g_clear_object (&p->relay);
  g_free (p);
}

static void cmacs_ai_prerun__step (CmacsAiPrerun *p);

static void
cmacs_ai_prerun__on_worked (GObject *source, GAsyncResult *res,
                            gpointer user_data)
{
  CmacsAiPrerun *p = user_data;
  CmacsAiToolWork *w = g_task_get_task_data (G_TASK (res));

  (void) source;
  cmacs_ai_tool_use_set_answer (p->next->data, w->text, w->is_error);
  p->next = p->next->next;
  p->approved = FALSE;
  cmacs_ai_prerun__step (p);
}

static void
cmacs_ai_prerun__work (GTask *task, gpointer source, gpointer data,
                       GCancellable *cancellable)
{
  (void) source;
  cmacs_ai_tool_work__run (data, cancellable);
  g_task_return_boolean (task, TRUE);
}

/* Ask whether the call may run: Qt, a string saying why not, or the
 * symbol `wait' when `cmacs-ai-harness--answer-tool' will say.  */
static Lisp_Object
cmacs_ai_prerun__ask (CmacsAiPrerun *p, const gchar *name,
                      const gchar *json, const gchar *id)
{
  Lisp_Object fn = intern_c_string ("cmacs-ai-harness--approve");
  Lisp_Object args[5], v;

  if (NILP (Ffboundp (fn)))
    return cmacs_ai_tool_verdict (name, json, id, false);
  if (cmacs_ai__questions == NULL)
    cmacs_ai__questions = g_hash_table_new (g_direct_hash, g_direct_equal);
  p->ticket = cmacs_ai__next_question++;
  if (p->ticket == 0)
    p->ticket = cmacs_ai__next_question++;
  g_hash_table_insert (cmacs_ai__questions, GUINT_TO_POINTER (p->ticket), p);
  args[0] = make_uint (p->relay->handle);
  args[1] = build_string (name);
  args[2] = build_string (json);
  args[3] = build_string (id);
  args[4] = make_uint (p->ticket);
  v = cmacs_dispatch_safe_callN_value (fn, 5, args);
  if (EQ (v, intern_c_string ("wait")))
    return v;
  g_hash_table_remove (cmacs_ai__questions, GUINT_TO_POINTER (p->ticket));
  p->ticket = 0;
  if (EQ (v, Qt) || STRINGP (v))
    return v;
  return build_string ("Not run: `cmacs-ai-tool-confirm' could not be asked");
}

/* Deal with calls until one has to be waited for. */
static void
cmacs_ai_prerun__step (CmacsAiPrerun *p)
{
  GCancellable *cancellable = g_task_get_cancellable (p->task);

  for (;;)
    {
      AiToolUse *use;
      JsonNode *in;
      const gchar *name, *id;
      g_autofree gchar *json = NULL;
      gint plan = AI_TOOL_APPROVAL_DEFAULT;

      if (g_cancellable_is_cancelled (cancellable))
        {
          g_task_return_new_error (p->task, G_IO_ERROR, G_IO_ERROR_CANCELLED,
                                   "Operation was cancelled");
          cmacs_ai_prerun__free (p);
          return;
        }
      if (p->next == NULL)
        {
          g_task_return_pointer (p->task, g_object_ref (p->response),
                                 g_object_unref);
          cmacs_ai_prerun__free (p);
          return;
        }

      use = p->next->data;
      name = ai_tool_use_get_name (use);
      id = ai_tool_use_get_id (use);
      name = name != NULL ? name : "";
      id = id != NULL ? id : "";

      if (!p->approved)
        {
          Lisp_Object v;

          /* What the conversation itself forbids, plan mode, it forbids
           * again when its loop gets there.  With the empty answer on
           * the call our own handler has no opinion.  */
          cmacs_ai_tool_use_set_answer (use, NULL, FALSE);
          g_signal_emit_by_name (p->exec, "approval-requested", use, &plan);
          if (plan == AI_TOOL_APPROVAL_DENY
              || plan == AI_TOOL_APPROVAL_DENY_ALL)
            {
              p->next = p->next->next;
              continue;
            }

          in = ai_tool_use_get_input (use);
          json = in != NULL ? json_to_string (in, FALSE) : g_strdup ("{}");
          v = cmacs_ai_prerun__ask (p, name, json, id);
          if (STRINGP (v))
            {
              cmacs_ai_tool_use_set_answer (use, SSDATA (v), TRUE);
              p->next = p->next->next;
              continue;
            }
          if (!EQ (v, Qt))
            return;             /* until the user has answered */
          p->approved = TRUE;
          /* That was Lisp, which can have cancelled the turn. */
          continue;
        }

      /* The quick ones that keep their state in the loop's executor --
       * `todo_write', `skill' -- are left to it.  */
      if (ai_tool_executor_is_builtin (p->exec, name))
        {
          p->next = p->next->next;
          p->approved = FALSE;
          continue;
        }

      /* Announced now, not when the loop comes to it.  A client that
       * streams has said so already; the transcript merges the two by
       * id, so one without an id is left to the loop.  */
      if (*id != '\0')
        {
          g_autoptr (AiEvent) event = ai_event_new_tool_started (use);
          ai_event_source_emit (AI_EVENT_SOURCE (p->relay), event);
        }

      if (g_hash_table_contains (p->relay->overrides, name))
        {
          g_autoptr (GTask) work = g_task_new (NULL, cancellable,
                                               cmacs_ai_prerun__on_worked, p);

          g_task_set_task_data (work,
                                cmacs_ai_tool_work__new (p->exec,
                                                         p->relay->real, use),
                                cmacs_ai_tool_work__free);
          g_task_run_in_thread (work, cmacs_ai_prerun__work);
          return;
        }

      /* Lisp, or an MCP handler, which is Lisp: here, in its turn. */
      {
        g_autoptr (GError) gerror = NULL;
        g_autofree gchar *text = ai_tool_executor_execute (p->exec, use,
                                                           cancellable,
                                                           &gerror);

        cmacs_ai_tool_use_set_answer (use, text != NULL ? text
                                      : gerror != NULL ? gerror->message
                                      : "tool execution failed",
                                      text == NULL);
        p->next = p->next->next;
        p->approved = FALSE;
      }
    }
}

/* ── Passing requests on ──────────────────────────────────────────── */

typedef struct
{
  GTask          *task;     /* owned: what the caller waits for */
  AiToolExecutor *exec;     /* owned when it is the harness's loop */
} CmacsAiRelayCall;

static void
cmacs_ai_relay__on_reply (GObject *source, GAsyncResult *res,
                          gpointer user_data)
{
  CmacsAiRelayCall *call = user_data;
  CmacsAiRelay *self = g_task_get_source_object (call->task);
  g_autoptr (AiResponse) response = NULL;
  g_autoptr (GError) gerror = NULL;
  bool streamed = g_task_get_task_data (call->task) != NULL;

  response = streamed
    ? ai_streamable_chat_stream_finish (AI_STREAMABLE (source), res, &gerror)
    : ai_provider_chat_finish (AI_PROVIDER (source), res, &gerror);

  if (response == NULL)
    {
      if (gerror != NULL)
        g_task_return_error (call->task, g_steal_pointer (&gerror));
      else
        g_task_return_new_error (call->task, AI_ERROR,
                                 AI_ERROR_INVALID_RESPONSE,
                                 "the provider produced no response");
    }
  else if (call->exec != NULL && ++self->turns < CMACS_AI_TURN_LIMIT
           && ai_response_has_tool_use (response))
    {
      CmacsAiPrerun *p = g_new0 (CmacsAiPrerun, 1);

      p->relay = g_object_ref (self);
      p->exec = g_object_ref (call->exec);
      p->response = g_steal_pointer (&response);
      p->task = g_object_ref (call->task);
      p->uses = ai_response_get_tool_uses (p->response);
      p->next = p->uses;
      cmacs_ai_prerun__step (p);
    }
  else
    g_task_return_pointer (call->task, g_steal_pointer (&response),
                           g_object_unref);

  g_clear_object (&call->exec);
  g_object_unref (call->task);
  g_free (call);
}

static void
cmacs_ai_relay__call (CmacsAiRelay *self, bool stream, GList *messages,
                      const gchar *system_prompt, gint max_tokens,
                      GList *tools, GCancellable *cancellable,
                      GAsyncReadyCallback callback, gpointer user_data)
{
  GTask *task = g_task_new (self, cancellable, callback, user_data);
  CmacsAiRelayCall *call;
  /* A subagent of the loop, and `web_fetch' asking for a summary, come
   * through here with a tool list of their own or none.  */
  bool looping = (self->exec != NULL && tools != NULL
                  && tools == ai_tool_executor_get_tools (self->exec));

  if (looping && self->script != NULL)
    {
      AiResponse *response = ai_response_new ("cmacs", "cmacs");

      if (!self->served)
        {
          ai_response_add_content_block (response,
                                         AI_CONTENT_BLOCK (g_object_ref (
                                           self->script)));
          ai_response_set_stop_reason (response, AI_STOP_REASON_TOOL_USE);
        }
      else
        ai_response_set_stop_reason (response, AI_STOP_REASON_END_TURN);
      self->served = TRUE;
      g_task_return_pointer (task, response, g_object_unref);
      g_object_unref (task);
      return;
    }

  if (looping)
    cmacs_ai_relay__override (self, self->exec);

  call = g_new0 (CmacsAiRelayCall, 1);
  call->task = task;
  call->exec = looping ? g_object_ref (self->exec) : NULL;
  stream = stream && AI_IS_STREAMABLE (self->real);
  g_task_set_task_data (task, stream ? self : NULL, NULL);
  if (stream)
    ai_streamable_chat_stream_async (AI_STREAMABLE (self->real), messages,
                                     system_prompt, max_tokens, tools,
                                     cancellable, cmacs_ai_relay__on_reply,
                                     call);
  else
    ai_provider_chat_async (AI_PROVIDER (self->real), messages,
                            system_prompt, max_tokens, tools, cancellable,
                            cmacs_ai_relay__on_reply, call);
}

static void
cmacs_ai_relay_chat_async (AiProvider *self, GList *messages,
                           const gchar *system_prompt, gint max_tokens,
                           GList *tools, GCancellable *cancellable,
                           GAsyncReadyCallback callback, gpointer user_data)
{
  cmacs_ai_relay__call (CMACS_AI_RELAY (self), false, messages, system_prompt,
                        max_tokens, tools, cancellable, callback, user_data);
}

static AiResponse *
cmacs_ai_relay_chat_finish (AiProvider *self, GAsyncResult *result,
                            GError **error)
{
  (void) self;
  return g_task_propagate_pointer (G_TASK (result), error);
}

static void
cmacs_ai_relay_chat_stream_async (AiStreamable *self, GList *messages,
                                  const gchar *system_prompt, gint max_tokens,
                                  GList *tools, GCancellable *cancellable,
                                  GAsyncReadyCallback callback,
                                  gpointer user_data)
{
  cmacs_ai_relay__call (CMACS_AI_RELAY (self), true, messages, system_prompt,
                        max_tokens, tools, cancellable, callback, user_data);
}

static AiResponse *
cmacs_ai_relay_chat_stream_finish (AiStreamable *self, GAsyncResult *result,
                                   GError **error)
{
  (void) self;
  return g_task_propagate_pointer (G_TASK (result), error);
}

static AiProviderType
cmacs_ai_relay_get_provider_type (AiProvider *self)
{
  return ai_provider_get_provider_type (
    AI_PROVIDER (CMACS_AI_RELAY (self)->real));
}

static const gchar *
cmacs_ai_relay_get_name (AiProvider *self)
{
  return ai_provider_get_name (AI_PROVIDER (CMACS_AI_RELAY (self)->real));
}

static const gchar *
cmacs_ai_relay_get_default_model (AiProvider *self)
{
  return ai_provider_get_default_model (
    AI_PROVIDER (CMACS_AI_RELAY (self)->real));
}

/* No list_models: models are listed on a client of their own. */
static void
cmacs_ai_relay_provider_init (AiProviderInterface *iface)
{
  iface->get_provider_type = cmacs_ai_relay_get_provider_type;
  iface->get_name = cmacs_ai_relay_get_name;
  iface->get_default_model = cmacs_ai_relay_get_default_model;
  iface->chat_async = cmacs_ai_relay_chat_async;
  iface->chat_finish = cmacs_ai_relay_chat_finish;
}

static void
cmacs_ai_relay_streamable_init (AiStreamableInterface *iface)
{
  iface->chat_stream_async = cmacs_ai_relay_chat_stream_async;
  iface->chat_stream_finish = cmacs_ai_relay_chat_stream_finish;
}

DEFUN ("cmacs-ai-harness--answer-tool", Fcmacs_ai_harness__answer_tool,
       Scmacs_ai_harness__answer_tool, 2, 2, 0,
       doc: /* Say whether the tool call waiting under TICKET may run.
VERDICT is t, or a string for the model saying why it was not run.
Returns nil when nothing waits under TICKET any more.  */)
  (Lisp_Object ticket, Lisp_Object verdict)
{
  CmacsAiPrerun *p;

  CHECK_FIXNAT (ticket);
  if (cmacs_ai__questions == NULL)
    return Qnil;
  p = g_hash_table_lookup (cmacs_ai__questions,
                           GUINT_TO_POINTER ((guint) XFIXNUM (ticket)));
  if (p == NULL)
    return Qnil;
  g_hash_table_remove (cmacs_ai__questions, GUINT_TO_POINTER (p->ticket));
  p->ticket = 0;
  if (EQ (verdict, Qt))
    p->approved = TRUE;
  else
    {
      cmacs_ai_tool_use_set_answer (p->next->data,
                                    STRINGP (verdict) ? SSDATA (verdict)
                                    : "Not run: the user refused this call",
                                    TRUE);
      p->next = p->next->next;
    }
  cmacs_ai_prerun__step (p);
  return Qt;
}

/* The provider HARNESS talks to, never the relay in front of it: what
 * kind it is, its model and its CLI settings are the provider's.  */
static GObject *
cmacs_ai_harness__provider (CmacsAiHarness *h)
{
  GObject *prov = ai_conversation_get_provider (h->conversation);

  return (prov != NULL && CMACS_IS_AI_RELAY (prov)
          ? CMACS_AI_RELAY (prov)->real : prov);
}

/* Tell the relay, if there is one, whose it is. */
static void
cmacs_ai_harness__own_relay (CmacsAiHarness *h)
{
  GObject *prov = ai_conversation_get_provider (h->conversation);

  if (prov != NULL && CMACS_IS_AI_RELAY (prov))
    {
      CMACS_AI_RELAY (prov)->exec =
        ai_conversation_get_executor (h->conversation);
      CMACS_AI_RELAY (prov)->handle = h->handle;
    }
}

/* Hold a new conversation of H's to the user's tool options. */
static void
cmacs_ai_harness__own_conversation (CmacsAiHarness *h)
{
  AiToolExecutor *exec = ai_conversation_get_executor (h->conversation);

  cmacs_ai_tools_apply_enabled (exec);
  cmacs_ai_tools_watch_approval (exec);
  cmacs_ai_harness__own_relay (h);
}

static void
cmacs_ai_harness__table_init (void)
{
  if (cmacs_ai__harnesses != NULL) return;
  cmacs_ai__harnesses = g_hash_table_new_full (g_direct_hash, g_direct_equal,
                                               NULL,
                                               cmacs_ai_harness__free);
}

static CmacsAiHarness *
cmacs_ai_harness__lookup (Lisp_Object handle)
{
  CmacsAiHarness *h;

  CHECK_FIXNAT (handle);
  cmacs_ai_harness__table_init ();

  h = g_hash_table_lookup (cmacs_ai__harnesses,
                           GUINT_TO_POINTER ((guint) XFIXNUM (handle)));

  if (h == NULL)
    error ("cmacs-ai-harness: bad handle %"pI"d", XFIXNUM (handle));

  return h;
}

/* ── Delivering events to Elisp ─────────────────────────────────
 *
 * One callback per harness, called as (CALLBACK EVENT &rest ARGS), so
 * the Elisp side has a single entry point to route rather than four
 * separate hooks to keep in step.  EVENT is a keyword.
 */

static void
cmacs_ai_harness__emit (CmacsAiHarness *h, Lisp_Object payload)
{
  Lisp_Object cb = cmacs_ai_harness__callback_lookup (h->handle);

  if (!NILP (cb))
    cmacs_dispatch_safe_call1 (cb, payload);
}

void
cmacs_ai_harness_emit_handle (guint handle, Lisp_Object payload)
{
  CmacsAiHarness *h;

  /* By handle, so an answer arriving after the session was freed has
   * nowhere to go and goes nowhere.  */
  h = (cmacs_ai__harnesses == NULL)
      ? NULL
      : g_hash_table_lookup (cmacs_ai__harnesses, GUINT_TO_POINTER (handle));

  if (h != NULL)
    cmacs_ai_harness__emit (h, payload);
}

static void
on_items_changed (GListModel *model, guint position, guint removed,
                  guint added, gpointer user)
{
  CmacsAiHarness *h = user;

  (void) model;

  cmacs_ai_harness__emit (h,
    list4 (intern (":items-changed"), make_uint (position),
           make_uint (removed), make_uint (added)));
}

static void
on_block_changed (AiTranscript *t, guint position, AiViewBlock *block,
                  gpointer user)
{
  CmacsAiHarness *h = user;

  (void) t;

  /* The block's id, not its position: positions shift when blocks are
   * removed and the Elisp side keys its region map on the id. */
  cmacs_ai_harness__emit (h,
    list3 (intern (":block-changed"), make_uint (position),
           make_fixnum ((EMACS_INT) ai_view_block_get_id (block))));
}

static void
on_busy_notify (GObject *obj, GParamSpec *pspec, gpointer user)
{
  CmacsAiHarness *h = user;

  (void) pspec;

  /* Before the turn's first request goes out. */
  if (ai_conversation_get_busy (AI_CONVERSATION (obj)))
    {
      GObject *prov = ai_conversation_get_provider (AI_CONVERSATION (obj));

      if (prov != NULL && CMACS_IS_AI_RELAY (prov))
        CMACS_AI_RELAY (prov)->turns = 0;
    }

  cmacs_ai_harness__emit (h,
    list2 (intern (":busy"),
           ai_conversation_get_busy (AI_CONVERSATION (obj)) ? Qt : Qnil));
}

static void
on_activity_notify (GObject *obj, GParamSpec *pspec, gpointer user)
{
  CmacsAiHarness *h = user;
  const gchar *activity;

  (void) pspec;

  activity = ai_conversation_get_activity (AI_CONVERSATION (obj));

  cmacs_ai_harness__emit (h,
    list2 (intern (":activity"),
           activity ? build_string (activity) : Qnil));
}

/* ── Provider construction ──────────────────────────────────────── */

/* Provider symbol -> AiProviderType, strictly.
 *
 * The table lives in cmacs-ai-config.c and every path shares it.  It
 * used to be copied here and in cmacs-ai-stream.c on the grounds that
 * it was too short to be worth sharing; what that cost was a provider
 * that worked in a chat buffer and did not exist in the harness, twice
 * over, as soon as ai-glib grew one. */
static AiProviderType
cmacs_ai_harness__provider_type (Lisp_Object sym)
{
  return cmacs_ai_provider_type_from_symbol (sym);
}

/* ── Provider switching, native history, reset, reports ──────────
 *
 * Everything below arrived in ai-glib alongside ai-tui's session work.
 * The TUI spends it on chrome this buffer deliberately does without --
 * panels, themes, animation -- but the capabilities underneath are not
 * chrome, and an Emacs buffer is a better place for most of them than a
 * terminal is: switching provider mid-session, starting genuinely
 * fresh, and reading the CLI's own transcript are all things you want
 * where you already keep the rest of your work.
 */

/* Signal wiring, factored out of cmacs-ai-harness-new so a reset can
 * rebuild the conversation and re-attach identically.  Two different
 * wirings for the same four signals is how streaming works before a
 * reset and silently stops after one. */
/* A C string that may be NULL or empty, as a Lisp string or nil. */
static Lisp_Object
cmacs_ai_harness__opt_string (const gchar *text)
{
  return (text != NULL && *text != '\0') ? build_string (text) : Qnil;
}

static void
cmacs_ai_harness__connect_signals (CmacsAiHarness *h)
{
  AiTranscript *t = ai_conversation_get_transcript (h->conversation);

  h->sig_items = g_signal_connect (t, "items-changed",
                                   G_CALLBACK (on_items_changed), h);
  /* Not optional.  Streaming mutates a block in place, which
   * ::items-changed does not cover -- without this the buffer shows
   * the first delta of each reply and then stops. */
  h->sig_block = g_signal_connect (t, "block-changed",
                                   G_CALLBACK (on_block_changed), h);
  h->sig_busy = g_signal_connect (h->conversation, "notify::busy",
                                  G_CALLBACK (on_busy_notify), h);
  h->sig_activity = g_signal_connect (h->conversation, "notify::activity",
                                      G_CALLBACK (on_activity_notify), h);
}

static void
cmacs_ai_harness__disconnect_signals (CmacsAiHarness *h)
{
  AiTranscript *t;

  if (h->conversation == NULL) return;

  t = ai_conversation_get_transcript (h->conversation);

  if (t != NULL)
    {
      if (h->sig_items) g_signal_handler_disconnect (t, h->sig_items);
      if (h->sig_block) g_signal_handler_disconnect (t, h->sig_block);
    }
  if (h->sig_busy)
    g_signal_handler_disconnect (h->conversation, h->sig_busy);
  if (h->sig_activity)
    g_signal_handler_disconnect (h->conversation, h->sig_activity);

  h->sig_items = h->sig_block = h->sig_busy = h->sig_activity = 0;
}

static GObject *
cmacs_ai_harness__make_provider (Lisp_Object provider_sym,
                                 Lisp_Object model)
{
  AiProviderType type;
  GObject *prov;
  g_autoptr (GError) gerror = NULL;

  if (NILP (provider_sym))
    type = ai_config_get_default_provider (ai_config_get_default ());
  else
    type = cmacs_ai_harness__provider_type (provider_sym);

  prov = ai_provider_factory_new (type, ai_config_get_default (), &gerror);

  if (prov == NULL)
    error ("cmacs-ai-harness: %s",
           gerror ? gerror->message : "could not build that provider");

  /* The factory builds from a type; a named endpoint's URL and key,
   * a named ACP agent's command line and the codex transport arrive
   * only here.  PROVIDER_SYM may be nil -- the configured default --
   * and the codex transport applies to that too.  */
  cmacs_ai_apply_provider_settings (provider_sym, prov);

  /* And a CLI agent's account, the same way every other client gets
   * one -- a second login that worked in a chat buffer and not here
   * would be the endpoint-table bug over again. */
  {
    gchar *why = cmacs_ai_apply_cli_config_dir (provider_sym, prov);
    if (why != NULL)
      {
        Lisp_Object msg = build_string (why);
        g_free (why);
        g_object_unref (prov);
        xsignal1 (Quser_error, msg);
      }
  }

  /* Leave claude's stdin open so a running turn can be steered
   * (`cmacs-ai-harness-steer').  Opt-in on ai-glib's side because an
   * open stdin changes what the child sees: a stand-in that reads to
   * EOF before answering would wait forever.  A real claude does not,
   * so it is on here unless `cmacs-ai-harness-steerable' says
   * otherwise.  A void variable -- the harness built from C before
   * its Elisp loaded -- reads as the default, t.  Here rather than in
   * `cmacs-ai-harness-new' so a provider switched to mid-session gets
   * it too.  */
  if (AI_IS_CLAUDE_CODE_CLIENT (prov))
    {
      Lisp_Object v =
        find_symbol_value (intern ("cmacs-ai-harness-steerable"));

      g_object_set (prov, "steerable",
                    (BASE_EQ (v, Qunbound) || !NILP (v)) ? TRUE : FALSE,
                    NULL);
    }

  /* Set after construction rather than passed in: the factory takes a
   * config, and the two client hierarchies spell the model setter
   * differently. */
  if (!NILP (model))
    {
      if (AI_IS_CLIENT (prov))
        ai_client_set_model (AI_CLIENT (prov), SSDATA (model));
      else if (AI_IS_CLI_CLIENT (prov))
        ai_cli_client_set_model (AI_CLI_CLIENT (prov), SSDATA (model));
    }

  return prov;
}

/* Register CONVERSATION (taking it) as a new harness session built from
 * the provider symbol PROVIDER_NAME (NULL: the default), give it the
 * harness layer, and return its handle. */
static guint
cmacs_ai_harness__adopt (AiConversation *conversation,
                         const gchar    *provider_name)
{
  CmacsAiHarness *h;
  guint handle;

  cmacs_ai_harness__table_init ();

  h = g_new0 (CmacsAiHarness, 1);
  h->handle = cmacs_ai__next_harness++;
  h->conversation = conversation;
  h->provider_name = g_strdup (provider_name);
  cmacs_ai_harness__own_conversation (h);

  /* The harness layer: the commands, skills and agents other tools keep
   * on disk, plus completion over them.  Scanning reads the user's
   * ~/.claude and friends, which is exactly the point -- a slash command
   * they already wrote should work here without being re-declared. */
  h->registry = ai_resource_registry_new ();
  ai_resource_registry_scan (h->registry);
  h->commands = ai_command_set_new (h->registry);
  ai_conversation_set_command_set (h->conversation, h->commands);

  h->completion = ai_completion_context_new (
    h->commands, ai_conversation_get_working_directory (h->conversation));

  cmacs_ai_harness__connect_signals (h);

  handle = h->handle;
  g_hash_table_replace (cmacs_ai__harnesses,
                        GUINT_TO_POINTER (handle), h);
  return handle;
}

/* ── DEFUNs: lifecycle ──────────────────────────────────────────── */

DEFUN ("cmacs-ai-harness-new", Fcmacs_ai_harness_new,
       Scmacs_ai_harness_new, 0, 3, 0,
       doc: /* Create an agentic harness session.  Returns an integer handle.

PROVIDER is a provider symbol or nil for the configured default.  MODEL
is a model string or nil.  DIRECTORY is the working directory the agent
runs in, or nil for `default-directory'.

The working directory is not cosmetic: it is what CLAUDE.md, .claude,
the project's own command files and every relative path a tool touches
resolve against.  An agent started in the wrong directory is a
different agent.

Free with `cmacs-ai-harness-free'.  */)
  (Lisp_Object provider, Lisp_Object model, Lisp_Object directory)
{
  AiConversation *conversation;
  g_autoptr (GObject) prov = NULL;
  g_autoptr (GObject) relay = NULL;
  guint handle;

  if (!NILP (provider)) CHECK_SYMBOL (provider);
  if (!NILP (model)) CHECK_STRING (model);
  if (!NILP (directory)) CHECK_STRING (directory);

  prov = cmacs_ai_harness__make_provider (provider, model);

  if (prov == NULL)
    error ("cmacs-ai-harness: could not build that provider");

  relay = cmacs_ai_relay_wrap (prov);
  conversation = ai_conversation_new (relay);

  if (!NILP (directory))
    {
      Lisp_Object enc = ENCODE_FILE (Fexpand_file_name (directory, Qnil));
      ai_conversation_set_working_directory (conversation, SSDATA (enc));
    }

  handle = cmacs_ai_harness__adopt (conversation,
                                    NILP (provider) ? NULL
                                    : SSDATA (SYMBOL_NAME (provider)));
  return make_uint (handle);
}

DEFUN ("cmacs-ai-harness-free", Fcmacs_ai_harness_free,
       Scmacs_ai_harness_free, 1, 1, 0,
       doc: /* Destroy harness HANDLE, cancelling any run in flight.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h;

  CHECK_FIXNAT (handle);
  cmacs_ai_harness__table_init ();

  h = g_hash_table_lookup (cmacs_ai__harnesses,
                           GUINT_TO_POINTER ((guint) XFIXNUM (handle)));

  if (h == NULL) return Qnil;

  if (ai_conversation_get_busy (h->conversation))
    ai_conversation_cancel (h->conversation);

  g_hash_table_remove (cmacs_ai__harnesses,
                       GUINT_TO_POINTER ((guint) XFIXNUM (handle)));
  return Qt;
}

DEFUN ("cmacs-ai-harness-set-callback", Fcmacs_ai_harness_set_callback,
       Scmacs_ai_harness_set_callback, 2, 2, 0,
       doc: /* Call FUNCTION when harness HANDLE changes.

FUNCTION is called with one argument, a list whose car is a keyword:

  (:items-changed POSITION REMOVED ADDED)
  (:block-changed POSITION BLOCK-ID)
  (:busy FLAG)
  (:activity STRING-OR-NIL)
  (:error MESSAGE [:kind KIND :reset TIMESTAMP])
  (:steer RESULT REASON TICKET)     see `cmacs-ai-harness-steer'
  (:builtin NAME ARGUMENTS)
  (:report KIND TEXT) / (:report-error MESSAGE)

An :error whose cause is a usage limit, a rate limit, a lapsed login or
an exhausted balance carries KIND -- `session-limit', `rate-limited',
`signed-out', `quota' -- and, when the provider said, the Unix time the
limit lifts.

The callback is held in a GC-rooted table for the life of the handle;
it is dropped when the harness is freed.  */)
  (Lisp_Object handle, Lisp_Object function)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  cmacs_ai_harness__callbacks_init ();
  Fputhash (make_uint (h->handle), function,
            Vcmacs_ai__harness_callbacks);
  return Qt;
}

/* ── DEFUNs: the input pipeline ─────────────────────────────────── */

static void
on_input_sent (GObject *source, GAsyncResult *result, gpointer user)
{
  /* The handle, not the struct.  This used to be handed the
   * CmacsAiHarness pointer, and `cmacs-ai-harness-free' on a busy
   * session cancels the conversation and frees that struct at once --
   * while the GTask, which holds its own ref on the conversation, still
   * completes later and called back into freed memory.  Killing a
   * harness buffer mid-turn was enough to reach it.  The signal
   * handlers never had the problem because freeing disconnects them;
   * an async callback cannot be disconnected, only made harmless.  */
  guint handle = GPOINTER_TO_UINT (user);
  CmacsAiHarness *h;
  g_autoptr (AiCommandResult) command = NULL;
  g_autoptr (GError) error = NULL;

  /* Finished unconditionally: the task owns COMMAND and ERROR until
   * this runs, whether or not anyone is left to hear about them.  */
  ai_conversation_send_input_finish (AI_CONVERSATION (source), result,
                                     &command, &error);

  h = (cmacs_ai__harnesses == NULL)
      ? NULL
      : g_hash_table_lookup (cmacs_ai__harnesses, GUINT_TO_POINTER (handle));

  if (h == NULL) return;

  if (error != NULL)
    {
      /* (:error MESSAGE), or (:error MESSAGE :kind KIND :reset TS) for
       * a usage limit, a 429, a lapsed login or an empty balance.  */
      cmacs_ai_harness__emit (h,
                              cmacs_ai_error_payload (error, "the turn failed"));
      return;
    }

  /* A built-in resolved locally and was never sent.  The conversation
   * cannot know what /clear means to a buffer, so it hands it back. */
  if (command != NULL)
    {
      const gchar *name = ai_command_result_get_name (command);
      const gchar *arguments = ai_command_result_get_arguments (command);

      cmacs_ai_harness__emit (h,
        list3 (intern (":builtin"),
               build_string (name ? name : ""),
               arguments ? build_string (arguments) : Qnil));
    }
}

DEFUN ("cmacs-ai-harness-send-input", Fcmacs_ai_harness_send_input,
       Scmacs_ai_harness_send_input, 2, 3, 0,
       doc: /* Send LINE through harness HANDLE's input pipeline.

Returns t.  The work is asynchronous; watch the callback registered with
`cmacs-ai-harness-set-callback' for what happens next.

LINE goes through the whole pipeline, not straight to the model: a slash
command is resolved, @ mentions are expanded, what you typed is what the
transcript records, and what the expansion produced is what is sent.
Those last two differ on purpose -- showing the expansion would bury a
one-line question under the file it pulled in, and hiding it would make
a surprising answer impossible to explain.

A line resolving to a built-in is not sent at all; it comes back to the
callback as (:builtin NAME ARGUMENTS).  A built-in sends no images
either: keep them for the next line.

Optional IMAGES are pictures sent with LINE: a list of plists
\(:file PATH) or (:data UNIBYTE-STRING :mime TYPE), or one such plist
\(see `cmacs-ai-image-parts').  They are read and checked now, before
anything is sent; a bad one signals `cmacs-ai-error'.  */)
  (Lisp_Object handle, Lisp_Object line, Lisp_Object images)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GList *imgs;

  CHECK_STRING (line);

  /* Last, because it may signal; ai-glib references the blocks it
   * keeps (transfer none), so the list is ours to free at once. */
  imgs = cmacs_ai_images_from_lisp (images);
  ai_conversation_send_input_images_async (h->conversation, SSDATA (line),
                                           imgs, NULL, on_input_sent,
                                           GUINT_TO_POINTER (h->handle));
  cmacs_ai_images_free (imgs);
  return Qt;
}

DEFUN ("cmacs-ai-harness-steer", Fcmacs_ai_harness_steer,
       Scmacs_ai_harness_steer, 2, 2, 0,
       doc: /* Put TEXT into the turn running on harness HANDLE.

Unlike `cmacs-ai-harness-send-input', which starts a turn, this hands
TEXT to the one already in flight, at the next point the engine itself
accepts input -- before its next model call, or at the top of the next
round of the tool loop.  Nothing is cancelled or restarted.  TEXT goes
in as written: no slash command is resolved and no @ mention expanded.

Returns a ticket number when the steer was sent, or nil when this
session has nothing that can be steered -- an engine with no way to
take input mid-turn (opencode, grok-build, cursor, antigravity, an ACP
agent, codex on its `exec' transport).  On nil nothing was sent and the
caller should queue TEXT for the next turn.

Otherwise the answer arrives on the session's event callback as
\(:steer RESULT REASON TICKET), RESULT being one of

  delivered      the running turn took the words.
  indeterminate  sent, and nothing confirmed it.  Counts as delivered:
                 queueing the words again risks running them twice.
  refused        provably not delivered (no turn is running, it ended
                 first, the engine said no).  REASON says why.

What is steered depends on where the tools run.  With local tools the
conversation's own tool loop takes the words, which is how the HTTP
providers -- whose clients cannot be steered -- get steering at all.
Otherwise the provider is asked directly; for claude-code that needs
`cmacs-ai-harness-steerable'.  */)
  (Lisp_Object handle, Lisp_Object text)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *target = NULL;
  guint id;

  CHECK_STRING (text);

  if (ai_conversation_get_local_tools (h->conversation))
    {
      /* The executor always can steer, and passes the words straight to
       * a provider that can take them mid-request by itself.  */
      AiToolExecutor *exec = ai_conversation_get_executor (h->conversation);

      if (exec != NULL)
        target = G_OBJECT (exec);
    }
  else
    {
      GObject *prov = cmacs_ai_harness__provider (h);

      /* can_steer answers for the instance where the class needs it
       * to: a codex client says yes only on its app-server transport.  */
      if (prov != NULL && AI_IS_STEERABLE (prov)
          && ai_steerable_can_steer (AI_STEERABLE (prov)))
        target = prov;
    }

  if (target == NULL)
    return Qnil;

  id = cmacs_ai_steer_start (target, SSDATA (text), h->handle, 0);
  return make_uint (id);
}

DEFUN ("cmacs-ai-harness-cancel", Fcmacs_ai_harness_cancel,
       Scmacs_ai_harness_cancel, 1, 1, 0,
       doc: /* Cancel the run in flight on harness HANDLE.  No-op if idle.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  if (!ai_conversation_get_busy (h->conversation)) return Qnil;

  ai_conversation_cancel (h->conversation);
  /* A CLI given a cgroup (`cmacs-ai-cli-cgroup') is ended whole: what it
   * started in a session of its own too.  After the cancel, so the run
   * reads as cancelled rather than as a CLI that died. */
  cmacs_ai_cli_cgroup_kill (cmacs_ai_harness__provider (h));
  return Qt;
}

DEFUN ("cmacs-ai-harness-clear", Fcmacs_ai_harness_clear,
       Scmacs_ai_harness_clear, 1, 1, 0,
       doc: /* Empty harness HANDLE's transcript, history and todos.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  ai_conversation_clear (h->conversation);
  return Qt;
}

DEFUN ("cmacs-ai-harness-busy-p", Fcmacs_ai_harness_busy_p,
       Scmacs_ai_harness_busy_p, 1, 1, 0,
       doc: /* Return t when harness HANDLE has a run in flight.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  return ai_conversation_get_busy (h->conversation) ? Qt : Qnil;
}

DEFUN ("cmacs-ai-harness-activity", Fcmacs_ai_harness_activity,
       Scmacs_ai_harness_activity, 1, 1, 0,
       doc: /* Return what harness HANDLE is doing, as a string, or nil.

A gerund like "Reading ai-glib.h" -- what the current turn is up to, for
a mode line.  Nil when idle.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  const gchar *activity = ai_conversation_get_activity (h->conversation);

  return activity ? build_string (activity) : Qnil;
}

/* ── DEFUNs: reading the transcript ─────────────────────────────── */

DEFUN ("cmacs-ai-harness-block-count", Fcmacs_ai_harness_block_count,
       Scmacs_ai_harness_block_count, 1, 1, 0,
       doc: /* Return how many blocks harness HANDLE's transcript holds.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  AiTranscript *t = ai_conversation_get_transcript (h->conversation);

  return make_uint (ai_transcript_get_n_blocks (t));
}

static Lisp_Object
cmacs_ai_harness__block_kind_symbol (AiViewBlockKind kind)
{
  switch (kind)
    {
    case AI_VIEW_BLOCK_TURN:     return intern ("turn");
    case AI_VIEW_BLOCK_TEXT:     return intern ("text");
    case AI_VIEW_BLOCK_THINKING: return intern ("thinking");
    case AI_VIEW_BLOCK_TOOL:     return intern ("tool");
    case AI_VIEW_BLOCK_STATUS:   return intern ("status");
    case AI_VIEW_BLOCK_TODO:     return intern ("todo");
    case AI_VIEW_BLOCK_AGENT:    return intern ("agent");
    default:                     return intern ("unknown");
    }
}

static AiViewBlock *
cmacs_ai_harness__block_by_id (CmacsAiHarness *h, EMACS_INT id,
                               guint *out_position)
{
  AiTranscript *t = ai_conversation_get_transcript (h->conversation);
  guint n = ai_transcript_get_n_blocks (t);
  guint i;

  for (i = 0; i < n; i++)
    {
      AiViewBlock *b = ai_transcript_get_block (t, i);

      if (b != NULL
          && (EMACS_INT) ai_view_block_get_id (b) == id)
        {
          if (out_position != NULL) *out_position = i;
          return b;
        }
    }

  return NULL;
}

DEFUN ("cmacs-ai-harness-block-at", Fcmacs_ai_harness_block_at,
       Scmacs_ai_harness_block_at, 2, 2, 0,
       doc: /* Describe the block at POSITION in harness HANDLE.

Returns a plist (:id N :kind SYMBOL :expanded FLAG :complete FLAG), or
nil when POSITION is past the end.

KIND is one of turn, text, thinking, tool, status, todo, agent.

Key anything long-lived on :id, never on POSITION: positions shift when
blocks are removed, ids are unique for the life of the process.  */)
  (Lisp_Object handle, Lisp_Object position)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  AiTranscript *t = ai_conversation_get_transcript (h->conversation);
  AiViewBlock *b;

  CHECK_FIXNAT (position);

  b = ai_transcript_get_block (t, (guint) XFIXNUM (position));

  if (b == NULL) return Qnil;

  return list (intern (":id"),
               make_fixnum ((EMACS_INT) ai_view_block_get_id (b)),
               intern (":kind"),
               cmacs_ai_harness__block_kind_symbol (
                 ai_view_block_get_kind (b)),
               intern (":expanded"),
               ai_view_block_get_expanded (b) ? Qt : Qnil,
               intern (":complete"),
               ai_view_block_get_complete (b) ? Qt : Qnil);
}

DEFUN ("cmacs-ai-harness-block-render", Fcmacs_ai_harness_block_render,
       Scmacs_ai_harness_block_render, 2, 3, 0,
       doc: /* Render block ID of harness HANDLE.

Returns (TEXT . SPANS), or nil when there is no such block.  SPANS is a
list of (START END TAG) where TAG is a style-role string such as
"tool-name" or "added".

START and END are BYTE offsets into TEXT, not character positions --
that is ai-glib's convention throughout, and a span never begins or ends
inside a multi-byte character, so converting with `byte-to-position' is
always exact.  Getting this wrong misplaces every face after the first
accented filename in the buffer.

Optional WIDTH wraps to that many terminal columns; the default of 0
means do not wrap, which is what Emacs wants -- it fills text itself and
would fight pre-wrapped content.  */)
  (Lisp_Object handle, Lisp_Object id, Lisp_Object width)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  AiViewBlock *b;
  g_autoptr (AiRenderedText) rendered = NULL;
  const gchar *text;
  Lisp_Object spans = Qnil;
  guint n, i;

  CHECK_FIXNUM (id);
  if (!NILP (width)) CHECK_FIXNAT (width);

  b = cmacs_ai_harness__block_by_id (h, XFIXNUM (id), NULL);

  if (b == NULL) return Qnil;

  rendered = ai_view_block_render (b,
                                   NILP (width) ? 0 : (guint) XFIXNUM (width));
  text = ai_rendered_text_get_text (rendered);
  n = ai_rendered_text_get_n_spans (rendered);

  /* Built back-to-front so the list comes out in span order without a
   * reverse: the spans are already sorted and a frontend applying them
   * out of order would still be correct, but a caller reading them
   * would not expect the shuffle. */
  for (i = n; i > 0; i--)
    {
      guint start, len;
      AiStyleTag tag;

      if (!ai_rendered_text_get_span (rendered, i - 1, &start, &len, &tag))
        continue;

      spans = Fcons (list3 (make_uint (start),
                            make_uint (start + len),
                            build_string (ai_style_tag_to_string (tag))),
                     spans);
    }

  return Fcons (build_string (text ? text : ""), spans);
}

DEFUN ("cmacs-ai-harness-set-expanded", Fcmacs_ai_harness_set_expanded,
       Scmacs_ai_harness_set_expanded, 3, 3, 0,
       doc: /* Expand or collapse block ID of harness HANDLE.

FLAG non-nil expands.  Returns t when the block exists.  The change
emits a block-changed event, so the buffer re-renders itself through the
normal path rather than the caller redrawing by hand.  */)
  (Lisp_Object handle, Lisp_Object id, Lisp_Object flag)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  AiViewBlock *b;

  CHECK_FIXNUM (id);

  b = cmacs_ai_harness__block_by_id (h, XFIXNUM (id), NULL);

  if (b == NULL) return Qnil;

  ai_view_block_set_expanded (b, !NILP (flag));
  return Qt;
}


/* ── DEFUNs: tools ──────────────────────────────────────────────── */

DEFUN ("cmacs-ai-harness-executor", Fcmacs_ai_harness_executor,
       Scmacs_ai_harness_executor, 1, 1, 0,
       doc: /* Return a tool-executor handle for harness HANDLE.

The handle names the AiToolExecutor the conversation already created for
itself, adopted into the same registry `cmacs-ai-tools-new' uses, so
`cmacs-ai-tools-register-mcp-bridge', `cmacs-ai-tools-register' and
`cmacs-ai-tools-set-search-provider' all work on it.

The same handle every time.  Minting a fresh one per call would register
the MCP bridge's tool callbacks onto the same executor again, and
`ai_tool_executor_register_callback' does not dedupe.

Freed with the harness; do not pass it to `cmacs-ai-tools-free'.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  AiToolExecutor *exec;

  if (h->executor_handle != 0)
    return make_uint (h->executor_handle);

  exec = ai_conversation_get_executor (h->conversation);
  if (exec == NULL)
    error ("cmacs-ai-harness: conversation has no executor");

  h->executor_handle = cmacs_ai_tools_adopt (exec);

  return make_uint (h->executor_handle);
}

DEFUN ("cmacs-ai-harness-set-local-tools",
       Fcmacs_ai_harness_set_local_tools,
       Scmacs_ai_harness_set_local_tools, 2, 2, 0,
       doc: /* Run harness HANDLE's tools in this process when FLAG.

Returns the value that actually stuck, which is not always FLAG: ai-glib
refuses local tools for a CLI provider, because those run their own
tools in their own process and ignore the tools argument entirely.  A
caller that reported the requested value would claim a claude-code
harness had local tools when it has none.

Without this the executor is decoration: the provider is sent no tools
array at all, and an agent-tuned model asked to do something will
describe a tool call in prose instead of making one.  */)
  (Lisp_Object handle, Lisp_Object flag)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  ai_conversation_set_local_tools (h->conversation, !NILP (flag));

  return ai_conversation_get_local_tools (h->conversation) ? Qt : Qnil;
}

DEFUN ("cmacs-ai-harness-local-tools-p",
       Fcmacs_ai_harness_local_tools_p,
       Scmacs_ai_harness_local_tools_p, 1, 1, 0,
       doc: /* Return t when harness HANDLE runs tools in this process.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  return ai_conversation_get_local_tools (h->conversation) ? Qt : Qnil;
}

DEFUN ("cmacs-ai-harness-set-system-prompt",
       Fcmacs_ai_harness_set_system_prompt,
       Scmacs_ai_harness_set_system_prompt, 2, 2, 0,
       doc: /* Set harness HANDLE's system prompt to PROMPT, or nil for none.

A model handed a tool array and no instructions is what produces a
narrated tool call rather than a made one.  */)
  (Lisp_Object handle, Lisp_Object prompt)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  if (!NILP (prompt)) CHECK_STRING (prompt);

  ai_conversation_set_system_prompt (h->conversation,
                                     NILP (prompt) ? NULL : SSDATA (prompt));
  return Qt;
}

DEFUN ("cmacs-ai-harness-cli-p", Fcmacs_ai_harness_cli_p,
       Scmacs_ai_harness_cli_p, 1, 1, 0,
       doc: /* Return t when harness HANDLE drives a command-line agent.

Which half of the tool wiring applies depends on this: an HTTP provider
takes a tools array built from the executor, a CLI one takes an MCP
config naming a server.  They are different mechanisms, not two
spellings of one.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  return (prov != NULL && AI_IS_CLI_CLIENT (prov)) ? Qt : Qnil;
}

DEFUN ("cmacs-ai-harness-set-mcp-config",
       Fcmacs_ai_harness_set_mcp_config,
       Scmacs_ai_harness_set_mcp_config, 2, 3, 0,
       doc: /* Point harness HANDLE's CLI agent at the MCP config PATH.

KIND is the endpoint kind, a string, defaulting to "mcp-config" (Claude
Code's schema).  Pass "mcp-config-opencode" or "mcp-config-grok" for a
provider that reads a different dialect; the provider decides how the
file is delivered.

Returns t when the provider took it, nil when it does not accept that
kind.  Nil is worth saying out loud: a session that looks tool-enabled
and has none is the failure this exists to prevent.  */)
  (Lisp_Object handle, Lisp_Object path, Lisp_Object kind)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  g_autoptr (AiAgentEndpoint) ep = NULL;
  g_autoptr (GError) gerror = NULL;
  Lisp_Object enc;

  CHECK_STRING (path);
  if (!NILP (kind)) CHECK_STRING (kind);

  enc = ENCODE_FILE (Fexpand_file_name (path, Qnil));
  ep = ai_agent_endpoint_new (NILP (kind) ? AI_ENDPOINT_KIND_MCP_CONFIG
                                          : SSDATA (kind),
                              SSDATA (enc));

  if (!ai_conversation_set_tool_endpoint (h->conversation, ep, &gerror))
    return Qnil;

  return Qt;
}

DEFUN ("cmacs-ai-harness-revoke-mcp-config",
       Fcmacs_ai_harness_revoke_mcp_config,
       Scmacs_ai_harness_revoke_mcp_config, 1, 1, 0,
       doc: /* Withdraw harness HANDLE's MCP config.  Returns t.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  g_autoptr (GError) gerror = NULL;

  ai_conversation_set_tool_endpoint (h->conversation, NULL, &gerror);

  return Qt;
}

DEFUN ("cmacs-ai-harness-todos", Fcmacs_ai_harness_todos,
       Scmacs_ai_harness_todos, 1, 1, 0,
       doc: /* Return harness HANDLE's todo list as ((LABEL . STATE) ...).

STATE is a string: "pending", "in_progress" or "completed".  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  AiToolExecutor *exec = ai_conversation_get_executor (h->conversation);
  Lisp_Object out = Qnil;
  guint n, i;

  if (exec == NULL) return Qnil;

  n = ai_tool_executor_get_n_todos (exec);
  for (i = 0; i < n; i++)
    {
      const gchar *content = NULL;
      AiTodoState state = AI_TODO_PENDING;

      if (!ai_tool_executor_get_todo_fields (exec, i, &content, &state))
        continue;

      out = Fcons (Fcons (build_string (content ? content : ""),
                          build_string (ai_todo_state_to_string (state))),
                   out);
    }

  return Fnreverse (out);
}

/* ── DEFUNs: export ─────────────────────────────────────────────── */

DEFUN ("cmacs-ai-harness-export", Fcmacs_ai_harness_export,
       Scmacs_ai_harness_export, 1, 2, 0,
       doc: /* Return harness HANDLE's session as a document string.

FORMAT is the symbol `text', `markdown' or `org'; the default is
`markdown'.

Every block is rendered expanded whatever the buffer is showing, so a
collapsed tool group still records which files it touched.  */)
  (Lisp_Object handle, Lisp_Object format)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  AiTranscript *t = ai_conversation_get_transcript (h->conversation);
  AiExportFormat fmt = AI_EXPORT_FORMAT_MARKDOWN;
  g_autofree gchar *doc = NULL;

  if (!NILP (format))
    {
      CHECK_SYMBOL (format);

      if (!ai_export_format_from_string (SSDATA (SYMBOL_NAME (format)), &fmt))
        error ("cmacs-ai-harness: unknown export format %s",
               SSDATA (SYMBOL_NAME (format)));
    }

  doc = ai_transcript_export (t, fmt);

  return build_string (doc ? doc : "");
}

DEFUN ("cmacs-ai-harness-export-extension",
       Fcmacs_ai_harness_export_extension,
       Scmacs_ai_harness_export_extension, 1, 1, 0,
       doc: /* Return the file extension for export FORMAT, without the dot.

From ai-glib, so that cmacs and `ai-tui' cannot disagree about what an
org export is called.  */)
  (Lisp_Object format)
{
  AiExportFormat fmt;

  CHECK_SYMBOL (format);

  if (!ai_export_format_from_string (SSDATA (SYMBOL_NAME (format)), &fmt))
    error ("cmacs-ai-harness: unknown export format %s",
           SSDATA (SYMBOL_NAME (format)));

  return build_string (ai_export_format_extension (fmt));
}

/* ── DEFUNs: completion ─────────────────────────────────────────── */

DEFUN ("cmacs-ai-harness-complete", Fcmacs_ai_harness_complete,
       Scmacs_ai_harness_complete, 3, 3, 0,
       doc: /* Complete TEXT at BYTE-POS for harness HANDLE.

Returns (START END CANDIDATES) where START and END are BYTE offsets into
TEXT bounding the token being completed, and CANDIDATES is a list of
(TEXT DISPLAY DESCRIPTION DIRECTORY-P).  Returns nil when there is
nothing to complete.

Let the library decide the range.  Recomputing it in Elisp -- "the word
before point", say -- disagrees the first time somebody completes
@src/co, where the token includes a slash.  */)
  (Lisp_Object handle, Lisp_Object text, Lisp_Object byte_pos)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  g_autoptr (AiCompletionResult) result = NULL;
  Lisp_Object candidates = Qnil;
  guint n, i;

  CHECK_STRING (text);
  CHECK_FIXNAT (byte_pos);

  if (h->completion == NULL) return Qnil;

  result = ai_completion_context_query (h->completion, SSDATA (text),
                                        (gsize) XFIXNUM (byte_pos));

  if (result == NULL) return Qnil;

  n = ai_completion_result_get_n_items (result);

  if (n == 0) return Qnil;

  for (i = n; i > 0; i--)
    {
      const gchar *ctext = NULL;
      const gchar *display = NULL;
      const gchar *description = NULL;
      const gchar *origin = NULL;
      gboolean is_dir = FALSE;

      /* Out-parameters, because a struct behind a pointer does not
       * survive introspection -- and the same reason this bridge exists
       * rather than a cmacs-gi call. */
      if (!ai_completion_result_get_item_fields (result, i - 1, &ctext,
                                                 &display, &description,
                                                 &origin, &is_dir))
        continue;

      candidates =
        Fcons (list4 (build_string (ctext ? ctext : ""),
                      display ? build_string (display) : Qnil,
                      description ? build_string (description)
                                  : Qnil,
                      is_dir ? Qt : Qnil),
               candidates);
    }

  return list3 (make_uint (ai_completion_result_get_start (result)),
                make_uint (ai_completion_result_get_end (result)),
                candidates);
}

DEFUN ("cmacs-ai-harness-commands", Fcmacs_ai_harness_commands,
       Scmacs_ai_harness_commands, 1, 1, 0,
       doc: /* Return the slash commands harness HANDLE knows.

A list of (NAME DESCRIPTION ARGUMENT-HINT ORIGIN), where ORIGIN says
where the command came from -- nil for a built-in, otherwise the harness
whose directory it was read from.

This is what makes /help answerable in the buffer rather than only in
the terminal frontend: the set is the library's, including every command
file the user already wrote for another tool.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GList *commands, *l;
  Lisp_Object out = Qnil;

  if (h->commands == NULL) return Qnil;

  commands = ai_command_set_list (h->commands);

  /* Built back-to-front so the result comes out in the library's order
   * rather than reversed. */
  commands = g_list_reverse (commands);

  for (l = commands; l != NULL; l = l->next)
    {
      AiCommand *c = l->data;
      const gchar *name = ai_command_get_name (c);
      const gchar *desc = ai_command_get_description (c);
      const gchar *hint = ai_command_get_argument_hint (c);
      const gchar *origin = ai_command_get_origin (c);

      out = Fcons (list4 (build_string (name ? name : ""),
                          desc ? build_string (desc) : Qnil,
                          hint ? build_string (hint) : Qnil,
                          origin ? build_string (origin) : Qnil),
                   out);
    }

  g_list_free_full (commands, g_object_unref);

  return out;
}

/* ── DEFUNs: working directory ──────────────────────────────────── */

DEFUN ("cmacs-ai-harness-working-directory",
       Fcmacs_ai_harness_working_directory,
       Scmacs_ai_harness_working_directory, 1, 1, 0,
       doc: /* Return harness HANDLE's working directory.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  const gchar *dir = ai_conversation_get_working_directory (h->conversation);

  return dir ? DECODE_FILE (build_unibyte_string (dir)) : Qnil;
}

DEFUN ("cmacs-ai-harness-set-working-directory",
       Fcmacs_ai_harness_set_working_directory,
       Scmacs_ai_harness_set_working_directory, 2, 2, 0,
       doc: /* Run harness HANDLE's agent in DIRECTORY from now on.  */)
  (Lisp_Object handle, Lisp_Object directory)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  Lisp_Object enc;

  CHECK_STRING (directory);
  enc = ENCODE_FILE (Fexpand_file_name (directory, Qnil));

  ai_conversation_set_working_directory (h->conversation, SSDATA (enc));

  /* Completion resolves @paths against the working directory, so it has
   * to follow -- otherwise /cwd moves the agent and leaves its file
   * completion pointing at where it used to be. */
  if (h->completion != NULL)
    ai_completion_context_set_working_directory (
      h->completion,
      ai_conversation_get_working_directory (h->conversation));

  return Qt;
}

DEFUN ("cmacs-ai-harness-provider-name", Fcmacs_ai_harness_provider_name,
       Scmacs_ai_harness_provider_name, 1, 1, 0,
       doc: /* Return the display name of harness HANDLE's provider.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);
  const gchar *name;

  if (prov == NULL || !AI_IS_PROVIDER (prov)) return Qnil;

  name = ai_provider_get_name (AI_PROVIDER (prov));

  return name ? build_string (name) : Qnil;
}

DEFUN ("cmacs-ai-harness-model", Fcmacs_ai_harness_model,
       Scmacs_ai_harness_model, 1, 1, 0,
       doc: /* Return the model harness HANDLE runs, or nil.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);
  const gchar *model = NULL;

  if (prov == NULL) return Qnil;

  if (AI_IS_CLIENT (prov))
    model = ai_client_get_model (AI_CLIENT (prov));
  else if (AI_IS_CLI_CLIENT (prov))
    model = ai_cli_client_get_model (AI_CLI_CLIENT (prov));

  return model ? build_string (model) : Qnil;
}

DEFUN ("cmacs-ai-harness-set-provider", Fcmacs_ai_harness_set_provider,
       Scmacs_ai_harness_set_provider, 2, 3, 0,
       doc: /* Move harness HANDLE onto PROVIDER, optionally running MODEL.

The conversation continues: the transcript, the completed message
history, the system prompt and the working directory all stay.  What
changes is who answers the next turn.

When HANDLE wraps a CLI and `cmacs-ai-harness-import-native-context-p'
is non-nil, that CLI's own transcript is harvested first and carried to
the new provider as context -- otherwise switching away from a coding
agent would silently drop everything it alone remembered.  See
`cmacs-ai-harness-carried-context'.

Signals an error while a turn is in flight, and if PROVIDER cannot
accept the tool endpoint this session is using; the current provider is
left untouched in both cases.  */)
  (Lisp_Object handle, Lisp_Object provider, Lisp_Object model)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  g_autoptr (GObject) prov = NULL;
  g_autoptr (GObject) relay = NULL;
  g_autoptr (GError) gerror = NULL;

  CHECK_SYMBOL (provider);
  if (!NILP (model)) CHECK_STRING (model);

  prov = cmacs_ai_harness__make_provider (provider, model);
  if (prov == NULL)
    error ("cmacs-ai-harness: could not build that provider");

  relay = cmacs_ai_relay_wrap (prov);
  if (!ai_conversation_set_provider (h->conversation, relay, &gerror))
    error ("cmacs-ai-harness: %s",
           gerror ? gerror->message : "could not switch provider");
  cmacs_ai_harness__own_relay (h);

  g_free (h->provider_name);
  h->provider_name = g_strdup (SSDATA (SYMBOL_NAME (provider)));
  return Qt;
}

DEFUN ("cmacs-ai-harness-import-native-context-p",
       Fcmacs_ai_harness_import_native_context_p,
       Scmacs_ai_harness_import_native_context_p, 1, 1, 0,
       doc: /* Return non-nil if HANDLE carries native history across a switch.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  return ai_conversation_get_import_native_context (h->conversation)
         ? Qt : Qnil;
}

DEFUN ("cmacs-ai-harness-set-import-native-context",
       Fcmacs_ai_harness_set_import_native_context,
       Scmacs_ai_harness_set_import_native_context, 2, 2, 0,
       doc: /* Set whether HANDLE carries native history across a switch to ENABLED.

A CLI keeps its own transcript that the in-process message history
knows nothing about.  With this on, switching provider first reads that
transcript and hands it to the new provider as context.  */)
  (Lisp_Object handle, Lisp_Object enabled)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  ai_conversation_set_import_native_context (h->conversation,
                                             !NILP (enabled));
  return NILP (enabled) ? Qnil : Qt;
}

DEFUN ("cmacs-ai-harness-native-context-limit",
       Fcmacs_ai_harness_native_context_limit,
       Scmacs_ai_harness_native_context_limit, 1, 1, 0,
       doc: /* Return the byte ceiling on HANDLE's carried native context.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  return make_uint (ai_conversation_get_native_context_limit (h->conversation));
}

DEFUN ("cmacs-ai-harness-set-native-context-limit",
       Fcmacs_ai_harness_set_native_context_limit,
       Scmacs_ai_harness_set_native_context_limit, 2, 2, 0,
       doc: /* Cap HANDLE's carried native context at LIMIT bytes.

Trimming keeps the END of the transcript -- the recent turns -- and says
so in the text it hands over, because a model given a silently truncated
history cannot tell that anything is missing.  */)
  (Lisp_Object handle, Lisp_Object limit)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  CHECK_FIXNAT (limit);
  ai_conversation_set_native_context_limit (h->conversation,
                                            (guint) XFIXNAT (limit));
  return limit;
}

DEFUN ("cmacs-ai-harness-carried-context", Fcmacs_ai_harness_carried_context,
       Scmacs_ai_harness_carried_context, 1, 1, 0,
       doc: /* Return the native history HANDLE is carrying, or nil.

Non-nil only after a provider switch that harvested one.  It is prepended
to the next turn; `cmacs-ai-harness-clear-carried-context' drops it.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  const gchar *text = ai_conversation_get_carried_context (h->conversation);

  return (text != NULL && *text != '\0') ? build_string (text) : Qnil;
}

DEFUN ("cmacs-ai-harness-clear-carried-context",
       Fcmacs_ai_harness_clear_carried_context,
       Scmacs_ai_harness_clear_carried_context, 1, 1, 0,
       doc: /* Drop the native history HANDLE is carrying.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);

  ai_conversation_clear_carried_context (h->conversation);
  return Qt;
}

DEFUN ("cmacs-ai-harness-native-session", Fcmacs_ai_harness_native_session,
       Scmacs_ai_harness_native_session, 1, 1, 0,
       doc: /* Return HANDLE's wrapped CLI's own session transcript, as a plist.

Keys are :provider, :session-id, :path, :kind, :messages (a count),
:compacted and :dropped.  :kind is `jsonl' for a transcript this build
can read and `unsupported' otherwise -- opencode, cursor and antigravity
keep history in SQLite and are deliberately not half-read, because a
partial import is invisible to the model that receives it.

Returns nil when HANDLE is not a CLI session, or when the CLI has no
transcript on disk yet.  Signals nothing: no session is an ordinary
answer, not a failure.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);
  g_autoptr (AiNativeSession) session = NULL;
  g_autoptr (GError) gerror = NULL;
  Lisp_Object kind, name, id, path;

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov)) return Qnil;

  session = ai_cli_client_read_native_session (AI_CLI_CLIENT (prov),
                                               &gerror);
  if (session == NULL) return Qnil;

  kind = (ai_native_session_get_kind (session) == AI_NATIVE_SESSION_JSONL)
         ? intern ("jsonl") : intern ("unsupported");

  /* Built one at a time rather than inside the listn() argument list.
   * Argument evaluation order is unspecified, so a shared cursor
   * assigned across the arguments reads back whichever value the
   * compiler felt like -- and puts the path under :session-id on a
   * build that evaluates right to left. */
  name = cmacs_ai_harness__opt_string (ai_native_session_get_provider (session));
  id = cmacs_ai_harness__opt_string (ai_native_session_get_session_id (session));
  path = cmacs_ai_harness__opt_string (ai_native_session_get_path (session));

  return listn (14,
    intern (":provider"), name,
    intern (":session-id"), id,
    intern (":path"), path,
    intern (":kind"), kind,
    intern (":messages"),
    make_uint (g_list_length (ai_native_session_get_messages (session))),
    intern (":compacted"),
    ai_native_session_get_compacted (session) ? Qt : Qnil,
    intern (":dropped"),
    make_uint (ai_native_session_get_dropped (session)));
}

DEFUN ("cmacs-ai-harness-native-context", Fcmacs_ai_harness_native_context,
       Scmacs_ai_harness_native_context, 1, 2, 0,
       doc: /* Return HANDLE's wrapped CLI's own transcript as context text.

MAX-BYTES caps the result, keeping the most recent turns; nil means the
`cmacs-ai-harness-native-context-limit' of this session.  Returns nil
when there is no readable native session.

This is what a provider switch carries.  Reading it directly is for
showing the user what would be carried, before carrying it.  */)
  (Lisp_Object handle, Lisp_Object max_bytes)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);
  g_autoptr (AiNativeSession) session = NULL;
  g_autoptr (GError) gerror = NULL;
  g_autofree gchar *text = NULL;
  gsize cap;

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov)) return Qnil;

  if (NILP (max_bytes))
    cap = ai_conversation_get_native_context_limit (h->conversation);
  else
    {
      CHECK_FIXNAT (max_bytes);
      cap = (gsize) XFIXNAT (max_bytes);
    }

  session = ai_cli_client_read_native_session (AI_CLI_CLIENT (prov),
                                               &gerror);
  if (session == NULL) return Qnil;

  text = ai_native_session_to_context_text (session, cap);

  return (text != NULL && *text != '\0') ? build_string (text) : Qnil;
}

DEFUN ("cmacs-ai-harness-set-env", Fcmacs_ai_harness_set_env,
       Scmacs_ai_harness_set_env, 2, 3, 0,
       doc: /* Set environment variable NAME to VALUE for HANDLE's CLI.

VALUE nil removes the variable.  Both are strings; NAME is not encoded
as a file name and VALUE is, because the only callers so far pass paths.

This is the escape hatch for a CLI whose configuration arrives through
the environment and not through an MCP config file.  Codex is the case
it exists for: it reads its MCP servers from CODEX_HOME/config.toml with
no flag pointing anywhere else, so ai-glib's codex client declares no
config endpoint at all and `cmacs-ai-harness-set-mcp-config' refuses it.
Pointing CODEX_HOME at an overlay is the delivery mechanism that works.

Signals an error when HANDLE is not a CLI session: an HTTP provider
spawns nothing to carry an environment.  */)
  (Lisp_Object handle, Lisp_Object name, Lisp_Object value)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  CHECK_STRING (name);
  if (!NILP (value)) CHECK_STRING (value);

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov))
    error ("cmacs-ai-harness: not a CLI session");

  if (NILP (value))
    ai_cli_client_unset_env (AI_CLI_CLIENT (prov), SSDATA (name));
  else
    {
      Lisp_Object enc = ENCODE_FILE (value);

      ai_cli_client_set_env (AI_CLI_CLIENT (prov), SSDATA (name),
                             SSDATA (enc));
    }

  return NILP (value) ? Qnil : Qt;
}

DEFUN ("cmacs-ai-harness-process-timeout",
       Fcmacs_ai_harness_process_timeout,
       Scmacs_ai_harness_process_timeout, 1, 1, 0,
       doc: /* Return HANDLE's per-run CLI deadline in milliseconds, or 0 if none.

Signals an error when HANDLE is not a CLI session; an HTTP provider has
no subprocess to put a deadline on.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov))
    error ("cmacs-ai-harness: not a CLI session");

  return make_int (ai_cli_client_get_process_timeout_ms (AI_CLI_CLIENT (prov)));
}

DEFUN ("cmacs-ai-harness-set-process-timeout",
       Fcmacs_ai_harness_set_process_timeout,
       Scmacs_ai_harness_set_process_timeout, 2, 2, 0,
       doc: /* Give HANDLE's CLI MILLISECONDS to finish one run; 0 removes the limit.

ai-glib sets no deadline by default: a long agentic run legitimately
outlives any deadline you would pick, and being killed mid-edit is worse
than waiting.  Set one to guard against a CLI wedged on a half-open
socket pinning the session forever.

Signals an error when HANDLE is not a CLI session.  */)
  (Lisp_Object handle, Lisp_Object milliseconds)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  CHECK_FIXNAT (milliseconds);

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov))
    error ("cmacs-ai-harness: not a CLI session");

  ai_cli_client_set_process_timeout_ms (AI_CLI_CLIENT (prov),
                                        (gint) XFIXNAT (milliseconds));
  return milliseconds;
}

DEFUN ("cmacs-ai-harness-background-wait",
       Fcmacs_ai_harness_background_wait,
       Scmacs_ai_harness_background_wait, 1, 1, 0,
       doc: /* Return how many milliseconds HANDLE waits for background work.

0 means it waits as long as the CLI runs.  Signals an error when HANDLE
is not a CLI session.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov))
    error ("cmacs-ai-harness: not a CLI session");

  return make_int (ai_cli_client_get_background_wait_ms (AI_CLI_CLIENT (prov)));
}

DEFUN ("cmacs-ai-harness-set-background-wait",
       Fcmacs_ai_harness_set_background_wait,
       Scmacs_ai_harness_set_background_wait, 2, 2, 0,
       doc: /* Let HANDLE's CLI run MILLISECONDS past an answer that left work open.

Claude Code can answer while a sub-agent or a background shell it
started is still going, and then answers again when that finishes.  This
bounds the wait for the second answer; when it runs out the run ends
with what it has.  0 waits as long as the CLI runs.

Signals an error when HANDLE is not a CLI session.  */)
  (Lisp_Object handle, Lisp_Object milliseconds)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  CHECK_FIXNAT (milliseconds);

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov))
    error ("cmacs-ai-harness: not a CLI session");

  ai_cli_client_set_background_wait_ms (AI_CLI_CLIENT (prov),
                                        (gint) min (XFIXNAT (milliseconds),
                                                    G_MAXINT));
  return milliseconds;
}

DEFUN ("cmacs-ai-harness-supports-fork-p",
       Fcmacs_ai_harness_supports_fork_p,
       Scmacs_ai_harness_supports_fork_p, 1, 1, 0,
       doc: /* Return t when HANDLE's CLI can resume its session as a copy.

True for claude-code and opencode, which `cmacs-ai-harness-fork' needs;
nil for any other CLI and for an HTTP provider.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  return (prov != NULL && AI_IS_CLI_CLIENT (prov)
          && ai_cli_client_supports_fork (AI_CLI_CLIENT (prov))) ? Qt : Qnil;
}

DEFUN ("cmacs-ai-harness-session-id", Fcmacs_ai_harness_session_id,
       Scmacs_ai_harness_session_id, 1, 1, 0,
       doc: /* Return the wrapped CLI's own session id for HANDLE, or nil.

nil before the CLI's first answer and for an HTTP provider.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);
  const gchar *id;

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov))
    return Qnil;
  id = ai_cli_client_get_session_id (AI_CLI_CLIENT (prov));
  return (id != NULL && *id != '\0') ? build_string (id) : Qnil;
}

DEFUN ("cmacs-ai-harness-fork", Fcmacs_ai_harness_fork,
       Scmacs_ai_harness_fork, 1, 1, 0,
       doc: /* Start a new harness session forked from HANDLE's CLI session.

Returns the new session's handle.  The new session is a branch: it has
HANDLE's completed message history, system prompt, working directory and
settings, a fresh provider of the same kind and model, and the wrapped
CLI's own session id with its fork flag set -- so its first turn resumes
that session as a copy (claude-code's --fork-session, opencode's --fork)
and HANDLE's own session is left exactly as it was.

The branch has its own transcript and executor: custom tools, the MCP
config and any `cmacs-ai-harness-set-env' variables are not carried, so
callers re-wire tools on it as after `cmacs-ai-harness-reset'.

Signals a `user-error' when HANDLE's CLI cannot fork (only claude-code
and opencode can) or has no session yet, and an error while a turn is in
flight.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);
  g_autoptr (GObject) fresh = NULL;
  g_autoptr (GError) gerror = NULL;
  g_autofree gchar *id = NULL;
  g_autofree gchar *name = NULL;
  AiConversation *branch;
  const gchar *model;
  Lisp_Object model_obj = Qnil;

  if (ai_conversation_get_busy (h->conversation))
    error ("cmacs-ai-harness: cannot fork while a turn is in flight");
  if (prov == NULL || !AI_IS_CLI_CLIENT (prov)
      || !ai_cli_client_supports_fork (AI_CLI_CLIENT (prov)))
    xsignal1 (Quser_error,
              build_string ("This session's CLI cannot fork a session "
                            "(claude-code and opencode can)"));
  id = g_strdup (ai_cli_client_get_session_id (AI_CLI_CLIENT (prov)));
  if (id == NULL || *id == '\0')
    xsignal1 (Quser_error,
              build_string ("Nothing to fork yet: the CLI has no session "
                            "until its first answer"));

  /* The same provider symbol and model, so the branch is built exactly
   * as the parent was: account, endpoint, cgroup and turn suffix come
   * from the same settings. */
  name = g_strdup (h->provider_name);
  model = ai_cli_client_get_model (AI_CLI_CLIENT (prov));
  if (model != NULL && *model != '\0')
    model_obj = build_string (model);
  fresh = cmacs_ai_harness__make_provider (name != NULL ? intern (name) : Qnil,
                                           model_obj);
  if (fresh == NULL)
    error ("cmacs-ai-harness: could not build a provider for the fork");

  /* ai_conversation_fork clears every resume flag on FRESH so a branch
   * cannot touch the parent's native session by accident; the fork is
   * asked for deliberately afterwards, and is one-shot. */
  branch = ai_conversation_fork (h->conversation, fresh, &gerror);
  if (branch == NULL)
    {
      /* error() longjmps past the autoptr cleanups: release first. */
      Lisp_Object msg = build_string (gerror != NULL ? gerror->message
                                                     : "could not fork");
      g_clear_object (&fresh);
      g_clear_error (&gerror);
      g_clear_pointer (&id, g_free);
      g_clear_pointer (&name, g_free);
      error ("cmacs-ai-harness: %s", SSDATA (msg));
    }

  ai_cli_client_set_session_id (AI_CLI_CLIENT (fresh), id);
  ai_cli_client_set_fork_session (AI_CLI_CLIENT (fresh), TRUE);

  ai_conversation_set_import_native_context (branch,
    ai_conversation_get_import_native_context (h->conversation));
  ai_conversation_set_native_context_limit (branch,
    ai_conversation_get_native_context_limit (h->conversation));
  {
    const gchar *suffix = ai_cli_client_get_turn_suffix (AI_CLI_CLIENT (prov));
    if (suffix != NULL)
      ai_cli_client_set_turn_suffix (AI_CLI_CLIENT (fresh), suffix);
  }
  ai_cli_client_set_process_timeout_ms (AI_CLI_CLIENT (fresh),
    ai_cli_client_get_process_timeout_ms (AI_CLI_CLIENT (prov)));
  ai_cli_client_set_background_wait_ms (AI_CLI_CLIENT (fresh),
    ai_cli_client_get_background_wait_ms (AI_CLI_CLIENT (prov)));

  return make_uint (cmacs_ai_harness__adopt (branch, name));
}

DEFUN ("cmacs-ai-harness-fork-pending-p", Fcmacs_ai_harness_fork_pending_p,
       Scmacs_ai_harness_fork_pending_p, 1, 1, 0,
       doc: /* Return t when HANDLE's next turn will fork its CLI session.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  return (prov != NULL && AI_IS_CLI_CLIENT (prov)
          && ai_cli_client_get_fork_session (AI_CLI_CLIENT (prov)))
    ? Qt : Qnil;
}

DEFUN ("cmacs-ai-harness-set-turn-suffix",
       Fcmacs_ai_harness_set_turn_suffix,
       Scmacs_ai_harness_set_turn_suffix, 2, 2, 0,
       doc: /* Set the text HANDLE's CLI appends to every turn's prompt.

SUFFIX nil restores ai-glib's own instruction, "" sends none, any other
string is sent verbatim from the next turn.  Signals an error when
HANDLE is not a CLI session.  */)
  (Lisp_Object handle, Lisp_Object suffix)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  if (!NILP (suffix))
    CHECK_STRING (suffix);
  if (prov == NULL || !AI_IS_CLI_CLIENT (prov))
    error ("cmacs-ai-harness: not a CLI session");
  ai_cli_client_set_turn_suffix (AI_CLI_CLIENT (prov),
                                 NILP (suffix) ? NULL
                                 : SSDATA (ENCODE_UTF_8 (suffix)));
  return suffix;
}

DEFUN ("cmacs-ai-harness-turn-suffix", Fcmacs_ai_harness_turn_suffix,
       Scmacs_ai_harness_turn_suffix, 1, 1, 0,
       doc: /* Return the text HANDLE's CLI actually appends to a turn, or nil.

nil for an HTTP provider.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov))
    return Qnil;
  return build_string (
    ai_cli_client_get_effective_turn_suffix (AI_CLI_CLIENT (prov)));
}

DEFUN ("cmacs-ai-harness-cgroup", Fcmacs_ai_harness_cgroup,
       Scmacs_ai_harness_cgroup, 1, 1, 0,
       doc: /* Return the cgroup directory HANDLE's CLI runs in, or nil.

See `cmacs-ai-cli-cgroup'.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  const gchar *dir =
    cmacs_ai_cli_cgroup (cmacs_ai_harness__provider (h));

  return dir != NULL ? DECODE_FILE (build_unibyte_string (dir)) : Qnil;
}

DEFUN ("cmacs-ai-harness-reset", Fcmacs_ai_harness_reset,
       Scmacs_ai_harness_reset, 1, 1, 0,
       doc: /* Start a genuinely fresh session on HANDLE's current provider.

Distinct from `cmacs-ai-harness-clear', which empties the transcript the
buffer renders and nothing else.  A wrapped CLI keeps its OWN session,
so after a clear it happily carries on resuming the conversation you
thought you had thrown away.  This drops that session id, turns off
`continue-session', and builds a new conversation -- which also forgets
tool approvals, todos and agent results.

Settings are kept: system prompt, working directory, token ceiling,
streaming, local-tools flag and the command set.

The executor is new, so any custom tools registered on the old one are
gone: callers must re-wire tools afterwards.  Signals an error while a
turn is in flight.  */)
  (Lisp_Object handle)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);
  g_autoptr (GObject) relay = NULL;
  AiConversation *fresh;
  const gchar *system_prompt;
  const gchar *directory;

  if (ai_conversation_get_busy (h->conversation))
    error ("cmacs-ai-harness: cannot reset while a turn is in flight");

  if (prov == NULL)
    error ("cmacs-ai-harness: session has no provider to reset onto");

  /* Hold the provider across the swap: the old conversation owns the
   * only other reference, and it is about to be dropped. */
  g_object_ref (prov);

  /* A cleared transcript is not a new session as far as the CLI is
   * concerned -- it resumes from its own id, and --continue overrides a
   * missing one.  Both have to go or "reset" resets nothing. */
  if (AI_IS_CLI_CLIENT (prov))
    {
      GParamSpec *spec;

      ai_cli_client_set_session_id (AI_CLI_CLIENT (prov), NULL);

      spec = g_object_class_find_property (G_OBJECT_GET_CLASS (prov),
                                           "continue-session");
      if (spec != NULL && (spec->flags & G_PARAM_WRITABLE) != 0)
        g_object_set (prov, "continue-session", FALSE, NULL);
    }

  /* The custom-tool closures belong to the outgoing executor.  Dropping
   * the handle here is what keeps them from being rooted for the life
   * of the process, exactly as at free time. */
  if (h->executor_handle != 0)
    {
      cmacs_ai_tools_drop (h->executor_handle);
      h->executor_handle = 0;
    }

  system_prompt = ai_conversation_get_system_prompt (h->conversation);
  directory = ai_conversation_get_working_directory (h->conversation);

  relay = cmacs_ai_relay_wrap (prov);
  fresh = ai_conversation_new (relay);

  if (system_prompt != NULL)
    ai_conversation_set_system_prompt (fresh, system_prompt);
  if (directory != NULL)
    ai_conversation_set_working_directory (fresh, directory);
  ai_conversation_set_max_tokens (fresh,
    ai_conversation_get_max_tokens (h->conversation));
  ai_conversation_set_stream (fresh,
    ai_conversation_get_stream (h->conversation));
  ai_conversation_set_local_tools (fresh,
    ai_conversation_get_local_tools (h->conversation));
  ai_conversation_set_import_native_context (fresh,
    ai_conversation_get_import_native_context (h->conversation));
  ai_conversation_set_native_context_limit (fresh,
    ai_conversation_get_native_context_limit (h->conversation));
  if (h->commands != NULL)
    ai_conversation_set_command_set (fresh, h->commands);

  cmacs_ai_harness__disconnect_signals (h);
  g_clear_object (&h->conversation);
  h->conversation = fresh;
  cmacs_ai_harness__own_conversation (h);
  cmacs_ai_harness__connect_signals (h);

  g_object_unref (prov);

  /* The buffer is rendering blocks that no longer exist. */
  cmacs_ai_harness__emit (h, list4 (intern (":items-changed"), make_uint (0),
                                    make_uint (0), make_uint (0)));

  return Qt;
}

/* ── Usage and history reports ────────────────────────────────────
 *
 * Strictly asynchronous, and not negotiably so: the query spawns the
 * CLI as a JSON-RPC peer and waits up to thirty seconds for it.  Thirty
 * seconds of a blocked Emacs is bad enough on its own; under `--gowl'
 * the editor is also the compositor, so it would be thirty seconds of a
 * frozen desktop.
 *
 * The result arrives through the harness's existing event callback, so
 * there is no second delivery mechanism to keep alive.  user_data is
 * the integer handle rather than the struct: a session freed while a
 * query is in flight must leave the callback with a stale handle to
 * fail to look up, not a dangling pointer to dereference.
 */

static void
on_report_finished (GObject *source, GAsyncResult *res, gpointer user)
{
  guint handle = GPOINTER_TO_UINT (user);
  CmacsAiHarness *h;
  g_autoptr (AiCliReport) report = NULL;
  g_autoptr (GError) gerror = NULL;
  g_autofree gchar *text = NULL;

  h = (cmacs_ai__harnesses == NULL)
      ? NULL
      : g_hash_table_lookup (cmacs_ai__harnesses, GUINT_TO_POINTER (handle));

  report = ai_cli_client_query_report_finish (AI_CLI_CLIENT (source), res,
                                              &gerror);

  /* The session went away while the CLI was answering.  Nothing to
   * deliver it to, and nothing wrong with that. */
  if (h == NULL) return;

  if (report == NULL)
    {
      cmacs_ai_harness__emit (h,
        list2 (intern (":report-error"),
               build_string (gerror ? gerror->message
                                    : "usage query failed")));
      return;
    }

  text = ai_cli_report_to_text (report);

  cmacs_ai_harness__emit (h,
    list3 (intern (":report"),
           (ai_cli_report_get_kind (report) == AI_CLI_REPORT_USAGE)
           ? intern ("usage") : intern ("history"),
           text ? build_string (text) : build_string ("")));
}

DEFUN ("cmacs-ai-harness-report-async", Fcmacs_ai_harness_report_async,
       Scmacs_ai_harness_report_async, 1, 3, 0,
       doc: /* Ask HANDLE's provider for a usage or history report.

KIND is `usage' (the default) or `history'.  LIMIT bounds how many
historical periods are asked for; nil means the provider's own default.

Returns t once the query is under way.  The answer arrives later on the
session's event callback as (:report KIND TEXT), or (:report-error
MESSAGE) -- never as a return value, because the query spawns the CLI
and waits on it, and Emacs must not.

Signals an error when the provider is not a CLI.  Only some CLIs report
at all: codex and grok do, over their own JSON-RPC; others answer with
an error through the callback.  */)
  (Lisp_Object handle, Lisp_Object kind, Lisp_Object limit)
{
  CmacsAiHarness *h = cmacs_ai_harness__lookup (handle);
  GObject *prov = cmacs_ai_harness__provider (h);
  AiCliReportKind report_kind = AI_CLI_REPORT_USAGE;
  guint n = 0;

  if (prov == NULL || !AI_IS_CLI_CLIENT (prov))
    error ("cmacs-ai-harness: usage reports need a CLI provider");

  if (!NILP (kind))
    {
      CHECK_SYMBOL (kind);
      if (EQ (kind, intern ("history")))
        report_kind = AI_CLI_REPORT_HISTORY;
      else if (!EQ (kind, intern ("usage")))
        error ("cmacs-ai-harness: report kind must be `usage' or `history'");
    }

  if (!NILP (limit))
    {
      CHECK_FIXNAT (limit);
      n = (guint) XFIXNAT (limit);
    }

  ai_cli_client_query_report_async (AI_CLI_CLIENT (prov), report_kind, n,
                                    NULL, on_report_finished,
                                    GUINT_TO_POINTER (h->handle));
  return Qt;
}

/* ── Registration ───────────────────────────────────────────────── */

void syms_of_cmacs_ai_harness (void);
void
syms_of_cmacs_ai_harness (void)
{
  Vcmacs_ai__harness_callbacks = Qnil;
  staticpro (&Vcmacs_ai__harness_callbacks);

  defsubr (&Scmacs_ai_harness_new);
  defsubr (&Scmacs_ai_harness_supports_fork_p);
  defsubr (&Scmacs_ai_harness_session_id);
  defsubr (&Scmacs_ai_harness_fork);
  defsubr (&Scmacs_ai_harness_fork_pending_p);
  defsubr (&Scmacs_ai_harness_set_turn_suffix);
  defsubr (&Scmacs_ai_harness_turn_suffix);
  defsubr (&Scmacs_ai_harness_cgroup);
  defsubr (&Scmacs_ai_harness_free);
  defsubr (&Scmacs_ai_harness_set_callback);
  defsubr (&Scmacs_ai_harness_send_input);
  defsubr (&Scmacs_ai_harness_steer);
  defsubr (&Scmacs_ai_harness_cancel);
  defsubr (&Scmacs_ai_harness_clear);
  defsubr (&Scmacs_ai_harness_busy_p);
  defsubr (&Scmacs_ai_harness_activity);
  defsubr (&Scmacs_ai_harness_block_count);
  defsubr (&Scmacs_ai_harness_block_at);
  defsubr (&Scmacs_ai_harness_block_render);
  defsubr (&Scmacs_ai_harness_set_expanded);
  defsubr (&Scmacs_ai_harness_executor);
  defsubr (&Scmacs_ai_harness_set_local_tools);
  defsubr (&Scmacs_ai_harness_local_tools_p);
  defsubr (&Scmacs_ai_harness_set_system_prompt);
  defsubr (&Scmacs_ai_harness_cli_p);
  defsubr (&Scmacs_ai_harness_set_mcp_config);
  defsubr (&Scmacs_ai_harness_revoke_mcp_config);
  defsubr (&Scmacs_ai_harness_todos);
  defsubr (&Scmacs_ai_harness_export);
  defsubr (&Scmacs_ai_harness_export_extension);
  defsubr (&Scmacs_ai_harness_complete);
  defsubr (&Scmacs_ai_harness_commands);
  defsubr (&Scmacs_ai_harness_working_directory);
  defsubr (&Scmacs_ai_harness_set_working_directory);
  defsubr (&Scmacs_ai_harness_provider_name);
  defsubr (&Scmacs_ai_harness_model);

  defsubr (&Scmacs_ai_harness_set_provider);
  defsubr (&Scmacs_ai_harness_import_native_context_p);
  defsubr (&Scmacs_ai_harness_set_import_native_context);
  defsubr (&Scmacs_ai_harness_native_context_limit);
  defsubr (&Scmacs_ai_harness_set_native_context_limit);
  defsubr (&Scmacs_ai_harness_carried_context);
  defsubr (&Scmacs_ai_harness_clear_carried_context);
  defsubr (&Scmacs_ai_harness_native_session);
  defsubr (&Scmacs_ai_harness_native_context);
  defsubr (&Scmacs_ai_harness_reset);
  defsubr (&Scmacs_ai_harness_report_async);
  defsubr (&Scmacs_ai_harness_process_timeout);
  defsubr (&Scmacs_ai_harness_set_process_timeout);
  defsubr (&Scmacs_ai_harness_background_wait);
  defsubr (&Scmacs_ai_harness_set_background_wait);
  defsubr (&Scmacs_ai_harness_set_env);
  defsubr (&Scmacs_ai_harness__answer_tool);
}

#endif /* HAVE_CMACS_AI */
