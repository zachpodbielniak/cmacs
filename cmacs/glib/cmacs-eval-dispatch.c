/*
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */

/* cmacs-eval-dispatch.c — shared dispatch for CMacs eval operations
 *
 * Transport-agnostic dispatch: the D-Bus service and socketpair IPC
 * handler both call these functions.  They run on the Emacs main
 * thread via the CMacs GMainContext.
 */

#include <config.h>

#ifdef HAVE_CMACS_GLIB

#include "lisp.h"
#include "keyboard.h"
#include "coding.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-glib-loop.h"
#ifdef HAVE_CMACS_GOWL
#include "cmacs-gowl.h"
#endif

#include <glib.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

/* ── waiting_for_input guard + safe_calln wrappers ─────────────────────
 *
 * See the long comment in dispatch_safe_eval below for the why.  These
 * helpers are the public API for any GLib callback that needs to
 * invoke Lisp.  They mirror safe_calln but clear waiting_for_input
 * around the call so signals stay inside the condition-case.
 *
 * They also bind `inhibit-interaction', for the same reason
 * dispatch_safe_eval does but with a worse failure mode if omitted.
 * These run from a GLib dispatch inside Emacs's pselect hook, so Lisp
 * that prompts enters a recursive edit *underneath* the dispatch: the
 * minibuffer's read_char calls wait_reading_process_output, which calls
 * xg_select, which dispatches the same GMainContext again.  The editor
 * wedges, and C-g cannot break it because waiting_for_input was cleared
 * on the way in.  Observed for real: a chat model called a tool whose
 * :confirm asked yes-or-no-p, and the whole session had to be killed.
 *
 * With this bound, a prompt signals `inhibited-interaction' instead,
 * which the surrounding condition-case turns into an ordinary error the
 * caller can report.
 *
 * Every dispatcher here goes through dispatch_enter for all of that, and
 * through internal_catch_all so that no `throw' crosses GLib.  */

/* How many of the dispatchers in this file are on the C stack: a Lisp
   form or function run for D-Bus, MCP, emacsctl, bacon, podomation or
   any GLib callback, as opposed to one the user ran.  C only, so no Lisp
   can rebind it, which `inhibit-interaction' does not promise: the form
   a client sends may bind that to nil itself.  */
static int dispatch_depth;

bool
cmacs_dispatch_in_progress_p (void)
{
  return dispatch_depth > 0;
}

/* Whether an Emacs timer is on the Lisp call stack.  */
static bool
in_timer_p (void)
{
  ptrdiff_t size = specpdl_ref_to_count (SPECPDL_INDEX ());
  Lisp_Object *frames;
  bool found = false;
  USE_SAFE_ALLOCA;

  /* All of it: a frame on the backtrace is an entry of the specpdl, so
     no depth of recursion puts the timer out of reach.  */
  SAFE_ALLOCA_LISP (frames, size + 1);
  get_backtrace (frames, size + 1);
  for (ptrdiff_t i = 0; i <= size && !found; i++)
    found = EQ (frames[i], Qtimer_event_handler);
  SAFE_FREE ();
  return found;
}

/* Whether the Lisp call stack says that this was planted where a command
   would run it: a hook is running, or the "command" is a message that
   came in as an event.  The frames come innermost first; the last is
   what the command loop, or whatever else calls Lisp from C, called.  */
static bool
planted_p (void)
{
  static const char *const runners[] = {
    "run-hooks", "run-hook-with-args", "run-hook-with-args-until-success",
    "run-hook-with-args-until-failure", "run-hook-wrapped",
    "run-mode-hooks", "dbus-handle-event", "file-notify-handle-event",
    "thread-handle-event",
  };
  ptrdiff_t size = specpdl_ref_to_count (SPECPDL_INDEX ());
  Lisp_Object names[G_N_ELEMENTS (runners)];
  Lisp_Object *frames;
  Lisp_Object outermost = Qnil;
  bool found = false;
  USE_SAFE_ALLOCA;

  for (size_t i = 0; i < G_N_ELEMENTS (runners); i++)
    names[i] = intern_c_string (runners[i]);
  SAFE_ALLOCA_LISP (frames, size + 1);
  /* It makes the ones it has no frame for nil.  */
  get_backtrace (frames, size + 1);
  for (ptrdiff_t i = 0; i <= size && !NILP (frames[i]); i++)
    {
      outermost = frames[i];
      for (size_t j = 0; j < G_N_ELEMENTS (runners); j++)
        found |= EQ (outermost, names[j]);
    }
  SAFE_FREE ();
  /* A hook C runs from the command loop has no frame of its own, but then
     the outermost one is the function on the hook.  */
  return found || !EQ (outermost, Qcommand_execute);
}

bool
cmacs_dispatch_asked_from_aside_p (void)
{
  /* Bound around brigade tool calls and by `cmacs-redact-as-model'.  The
     human-only commands ask the same in Lisp
     (`cmacs-gsurf-page--model-facing-p', `cmacs-journal-agent-context-p').
     One that is not defined, its package not being loaded, is nil.  */
  static const char *const vars[] = {
    "cmacs-brigade-current-call",
    "cmacs-redact--as-model",
    "cmacs-redact--in-tool-call",
    "cmacs-journal--in-tool-call",
  };

  /* The thread before anything that touches Lisp.  */
  if (!cmacs_glib_on_main_thread () || cmacs_dispatch_in_progress_p ()
      || in_timer_p () || inhibit_interaction)
    return true;
  for (size_t i = 0; i < G_N_ELEMENTS (vars); i++)
    {
      Lisp_Object value = find_symbol_value (intern_c_string (vars[i]));

      if (!BASE_EQ (value, Qunbound) && !NILP (value))
        return true;
    }

  /* Batch has no command loop, and nobody's next command to plant things
     in.  This is C's variable; Lisp binds another.  */
  if (noninteractive)
    return false;
  /* The first two: a process filter or sentinel, and what redisplay
     calls, which also run in the middle of a command that waits.  */
  return running_asynch_code || redisplaying_p || planted_p ();
}

/* Undo dispatch_enter.  A decrement, not a restore of the old value:
   while a callback sleeps, a Lisp thread may enter and leave a
   dispatcher of its own, in any order.  */
static void
dispatch_leave (int was_waiting)
{
  dispatch_depth--;
  if (was_waiting)
    set_waiting_for_input (input_available_clear_time);
}

/* Everything a Lisp call from a GLib callback needs, undone by an
   unbind_to of the value returned -- and so on a non-local exit too.  */
static specpdl_ref
dispatch_enter (void)
{
  specpdl_ref count = SPECPDL_INDEX ();
  bool was_waiting = waiting_for_input;

  record_unwind_protect_int (dispatch_leave, was_waiting);
  dispatch_depth++;
  if (was_waiting)
    clear_waiting_for_input ();
  specbind (intern ("inhibit-interaction"), Qt);
  return count;
}

/* ── No `throw' leaves a GLib callback ─────────────────────────────────
 *
 * A condition-case catches signals, not throws.  Lisp run from a GLib
 * callback can throw to a `catch' that is still on the stack below the
 * dispatch -- the callback runs inside whatever called sit-for or
 * accept-process-output -- and the longjmp then went straight over
 * g_main_context_dispatch.  GLib was left with the context acquired and
 * its dispatch list half walked, and cmacs with its "dispatching" flag
 * set, so no D-Bus call, no GLib timer and no deferred gowl signal ran
 * again until a restart.
 *
 * So a throw stops here.  It is never carried on once GLib has
 * returned: the caller's `catch' is about the caller's own code, not
 * about whatever callback happened to run while it waited.  A callback's
 * throw is reported in *Messages* and dropped, an RPC form's is the
 * error the client gets.
 *
 * One throw is not the callback's: `while-no-input' waiting further
 * down, for which typing makes process_quit_flag throw to
 * `throw-on-input' from wherever Lisp is running.  That one is put back
 * as the pending quit flag it came from, and Emacs throws again at the
 * next quit check, after GLib has returned.
 *
 * C-g is a signal, `quit', and is caught here like any other: it ends
 * the callback, or the RPC form with the error "Quit", not the command
 * that was waiting.  */

/* The name of the tag in VAL, the (TAG . VALUE) of a throw, for a
   message.  Only a symbol is named: printing anything else can signal,
   and this runs outside every handler.  */
static Lisp_Object
dispatch_throw_tag (Lisp_Object val)
{
  Lisp_Object tag = CONSP (val) ? XCAR (val) : Qnil;

  return SYMBOLP (tag) ? SYMBOL_NAME (tag) : build_string ("(an object)");
}

/* True if VAL is the throw of a `while-no-input' below the callback,
   which is then pending again.  */
static bool
dispatch_rearm_throw_on_input (Lisp_Object val)
{
  if (NILP (Vthrow_on_input) || !CONSP (val)
      || !EQ (XCAR (val), Vthrow_on_input))
    return false;
  Vquit_flag = Vthrow_on_input;
  return true;
}

struct dispatch_call
{
  ptrdiff_t nargs;
  Lisp_Object *args;
};

static Lisp_Object
dispatch_contained_body (void *data)
{
  struct dispatch_call *call = data;

  return safe_funcall (call->nargs, call->args);
}

static Lisp_Object
dispatch_contained_exit (enum nonlocal_exit type, Lisp_Object val)
{
  if (type == NONLOCAL_EXIT_THROW && !dispatch_rearm_throw_on_input (val))
    add_to_log ("cmacs: `throw' to %s out of a GLib callback dropped",
                dispatch_throw_tag (val));
  return Qnil;
}

/* Call FN with the NARGS arguments ARGS and return its value, nil if FN
   is nil or its call signalled or threw.  Must run on the Emacs main
   thread.  */
Lisp_Object
cmacs_dispatch_safe_callN_value (Lisp_Object fn, ptrdiff_t nargs,
                                 Lisp_Object *args)
{
  struct dispatch_call call;
  Lisp_Object *full, result;
  specpdl_ref count;
  USE_SAFE_ALLOCA;

  if (NILP (fn))
    return Qnil;

  SAFE_ALLOCA_LISP (full, nargs + 1);
  full[0] = fn;
  if (nargs > 0)
    memcpy (full + 1, args, nargs * sizeof (Lisp_Object));
  call.nargs = nargs + 1;
  call.args = full;

  count = dispatch_enter ();
  result = internal_catch_all (dispatch_contained_body, &call,
                               dispatch_contained_exit);
  unbind_to (count, Qnil);
  SAFE_FREE ();
  return result;
}

void
cmacs_dispatch_safe_callN (Lisp_Object fn, ptrdiff_t nargs,
                           Lisp_Object *args)
{
  cmacs_dispatch_safe_callN_value (fn, nargs, args);
}

void
cmacs_dispatch_safe_call1 (Lisp_Object fn, Lisp_Object a1)
{
  Lisp_Object args[1] = { a1 };
  cmacs_dispatch_safe_callN (fn, 1, args);
}

void
cmacs_dispatch_safe_call2 (Lisp_Object fn, Lisp_Object a1, Lisp_Object a2)
{
  Lisp_Object args[2] = { a1, a2 };
  cmacs_dispatch_safe_callN (fn, 2, args);
}

void
cmacs_dispatch_safe_call3 (Lisp_Object fn, Lisp_Object a1,
                           Lisp_Object a2, Lisp_Object a3)
{
  Lisp_Object args[3] = { a1, a2, a3 };
  cmacs_dispatch_safe_callN (fn, 3, args);
}

/* ── One-shot callback registry ──────────────────────────────────────── */

static Lisp_Object cmacs_dispatch__cb_table;
static gboolean    cmacs_dispatch__cb_table_init;
static _Atomic uint64_t cmacs_dispatch__next_cookie = 1;

static void
cb_table_ensure (void)
{
  if (cmacs_dispatch__cb_table_init)
    return;
  cmacs_dispatch__cb_table_init = TRUE;
  cmacs_dispatch__cb_table = CALLN (Fmake_hash_table, QCtest, Qeql);
  staticpro (&cmacs_dispatch__cb_table);
}

uint64_t
cmacs_dispatch_callback_register (Lisp_Object fn)
{
  if (NILP (fn))
    return 0;
  cb_table_ensure ();
  uint64_t cookie = atomic_fetch_add (&cmacs_dispatch__next_cookie, 1);
  Fputhash (make_uint (cookie), fn, cmacs_dispatch__cb_table);
  return cookie;
}

static Lisp_Object
cb_pop (uint64_t cookie)
{
  if (!cmacs_dispatch__cb_table_init || cookie == 0)
    return Qnil;
  Lisp_Object key = make_uint (cookie);
  Lisp_Object fn  = Fgethash (key, cmacs_dispatch__cb_table, Qnil);
  Fremhash (key, cmacs_dispatch__cb_table);
  return fn;
}

void
cmacs_dispatch_callback_invoke1 (uint64_t cookie, Lisp_Object a1)
{
  Lisp_Object fn = cb_pop (cookie);
  if (NILP (fn))
    return;
  cmacs_dispatch_safe_call1 (fn, a1);
}

void
cmacs_dispatch_callback_invokeN (uint64_t cookie, ptrdiff_t nargs,
                                 Lisp_Object *args)
{
  Lisp_Object fn = cb_pop (cookie);
  if (NILP (fn))
    return;
  cmacs_dispatch_safe_callN (fn, nargs, args);
}

void
cmacs_dispatch_callback_drop (uint64_t cookie)
{
  (void) cb_pop (cookie);
}

/* ── Safe evaluation helpers ───────────────────────────────────────── */

static Lisp_Object
dispatch_eval_body (Lisp_Object form)
{
  return Feval (form, Qnil);
}

static Lisp_Object
dispatch_eval_error (Lisp_Object err)
{
  return Fcons (Qerror, Ferror_message_string (err));
}

/* Guarded wrapper around internal_condition_case_1.
 *
 * GLib callbacks that come through cmacs_dispatch_* may run while the
 * main thread is inside read_char / sit_for with `waiting_for_input'
 * set to true (e.g. the MCP server's GIO sources are attached to the
 * default GMainContext dispatched from `xg_select`, which does *not*
 * go through `cmacs_glib_dispatch` and therefore does not clear the
 * flag).  If a Lisp error is signaled from that state, signal_or_quit
 * hits its "impossible" branch and calls emacs_abort before
 * internal_condition_case_1 ever sees the signal -- aborting the
 * whole emacs process on what should be a recoverable error.
 *
 * Temporarily clearing waiting_for_input mirrors the guard in
 * cmacs_glib_dispatch (cmacs-glib-loop.c) and keeps signals inside
 * the condition-case where they belong.
 *
 * The wrapper also binds `inhibit-interaction' to t.  Every caller of
 * this path (MCP tools, D-Bus Eval, bacon/crispy IPC, emacsctl) is an
 * RPC gateway with no user on the other end: if the form reaches a
 * minibuffer prompt -- `save-buffer' asking for a coding system,
 * `kill-buffer' asking about unsaved changes, an `interactive' spec
 * with a prompt -- Emacs enters a recursive edit *inside the GLib
 * dispatch* and reads real keyboard input.  The request never returns,
 * the client blocks forever, and the editor is left nested in a
 * recursive edit under xg_select.  With the binding in place such a
 * prompt signals `inhibited-interaction' instead, which the
 * condition-case below turns into an ordinary error reply.
 *
 * Callers that genuinely supply their own input (the MCP send_keys
 * tool, which drives a keyboard macro) opt back in by binding
 * `inhibit-interaction' to nil inside the form they submit. */
struct dispatch_form
{
  Lisp_Object (*body) (Lisp_Object);
  Lisp_Object arg;
};

static Lisp_Object
dispatch_guarded_body (void *data)
{
  struct dispatch_form *form = data;

  return internal_condition_case_1 (form->body, form->arg, Qt,
                                    dispatch_eval_error);
}

static Lisp_Object
dispatch_guarded_exit (enum nonlocal_exit type, Lisp_Object val)
{
  /* A signal gets this far only when putting the first one into words
     signalled too.  */
  if (type != NONLOCAL_EXIT_THROW)
    return Fcons (Qerror, build_string ("The form signalled an error that "
                                        "cannot be printed"));
  if (dispatch_rearm_throw_on_input (val))
    return Fcons (Qerror, build_string ("Interrupted by user input"));
  return Fcons (Qerror,
                CALLN (Fformat,
                       build_string ("No catch for tag in this form: %s"),
                       dispatch_throw_tag (val)));
}

static Lisp_Object
dispatch_guarded (Lisp_Object (*body) (Lisp_Object), Lisp_Object arg)
{
  struct dispatch_form form = { body, arg };
  specpdl_ref count = dispatch_enter ();
  Lisp_Object result = internal_catch_all (dispatch_guarded_body, &form,
                                           dispatch_guarded_exit);

  return unbind_to (count, result);
}

static Lisp_Object
dispatch_safe_eval (Lisp_Object form)
{
  return dispatch_guarded (dispatch_eval_body, form);
}

/* Read the first form of STRING, evaluate it and return the value
   printed.  All three run INSIDE the condition-case, which is the point.
   The reader signals on unbalanced parens or a bad escape exactly like
   `eval' signals on a bad form, and every caller here is an RPC gateway
   feeding it text from a client.  Reading before the guard was installed
   let a malformed expression escape through g_main_context_dispatch --
   an emacs_abort when waiting_for_input was set (signal_or_quit's
   "impossible" branch), a non-local exit through GLib's dispatch loop
   otherwise.  The printer signals too, on a value nested too deeply, and
   printing after the guard was gone did the same.  Returning the text
   also keeps a VALUE shaped like (error . X) from being taken for the
   error reply.  */
static Lisp_Object
dispatch_read_eval_print_body (Lisp_Object string)
{
  return Fprin1_to_string (Feval (Fcar (Fread_from_string (string, Qnil,
                                                           Qnil)),
                                  Qnil),
                           Qnil, Qnil);
}

/* The same, except that a string is returned as it is.  */
static Lisp_Object
dispatch_read_eval_text_body (Lisp_Object string)
{
  Lisp_Object value = Feval (Fcar (Fread_from_string (string, Qnil, Qnil)),
                             Qnil);

  return STRINGP (value) ? value : Fprin1_to_string (value, Qnil, Qnil);
}

static gboolean
dispatch_result_is_error (Lisp_Object result)
{
  return CONSP (result) && EQ (XCAR (result), Qerror);
}

#define CMACS_DISPATCH_ERROR_DOMAIN (g_quark_from_static_string ("cmacs-dispatch"))

gchar *
cmacs_dispatch_string_to_utf8 (Lisp_Object str)
{
  Lisp_Object enc;

  if (!STRINGP (str))
    return g_strdup ("");

  /* Emacs's internal encoding is UTF-8 for every Unicode character,
     but not for the rest of what a string can hold: a raw byte from a
     binary buffer is stored as a two-byte sequence starting 0xC0/0xC1,
     and a unibyte string carries its bytes as they are.  Handed to
     g_variant_new ("(s)") or a JSON generator as-is, such a string is
     rejected on the way out and the client sits on an answer that
     never comes.  Encode to UTF-8 first, then replace whatever still
     is not UTF-8 -- the raw bytes -- with U+FFFD, which is a visible
     answer rather than a stalled one.  */
  enc = STRING_MULTIBYTE (str) ? ENCODE_UTF_8 (str) : str;
  return g_utf8_make_valid (SSDATA (enc), SBYTES (enc));
}

/* The error message of a (error . MSG) dispatch result as valid
   UTF-8, or a placeholder.  Caller g_frees.  */
static gchar *
dispatch_error_message (Lisp_Object result)
{
  Lisp_Object msg = XCDR (result);

  return STRINGP (msg)
    ? cmacs_dispatch_string_to_utf8 (msg)
    : g_strdup ("unknown error");
}

/* ── Public API ────────────────────────────────────────────────────── */

/* Run BODY on ARG under the guard.  Its value is a string, returned as
   UTF-8; NULL with *ERROR set when it did not finish.  */
static gchar *
dispatch_guarded_text (Lisp_Object (*body) (Lisp_Object), Lisp_Object arg,
                       GError **error)
{
  Lisp_Object result = dispatch_guarded (body, arg);

  if (dispatch_result_is_error (result))
    {
      g_autofree gchar *msg = dispatch_error_message (result);
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1, "%s", msg);
      return NULL;
    }
  return cmacs_dispatch_string_to_utf8 (result);
}

gchar *
cmacs_dispatch_eval (const gchar *expression, GError **error)
{
  return dispatch_guarded_text (dispatch_read_eval_print_body,
                                build_string (expression), error);
}

/* Strings are returned verbatim so callers get raw text; any other
   value type falls back to its printed representation. */
gchar *
cmacs_dispatch_eval_string (const gchar *expression, GError **error)
{
  return dispatch_guarded_text (dispatch_read_eval_text_body,
                                build_string (expression), error);
}

/* ── String quoting for generated Lisp and JSON ───────────────────────
 *
 * Every RPC surface builds Lisp source with printf, so an argument that
 * lands inside a string literal has to be quoted for the Lisp reader.
 * Only `"' and `\' can end or escape a literal; everything else,
 * newlines and non-ASCII included, is taken verbatim by `read'.
 *
 * This deliberately replaces g_strescape: that emits every byte at or
 * above 0x80 as an octal escape, and the reader turns "\303\251" into
 * two raw bytes rather than the character they encode (lread.c: octal
 * escapes yield BYTE8_TO_CHAR), so a search for "é" through the MCP
 * edit tools never matched and an insert showed up as \303\251.  */
gchar *
cmacs_dispatch_lisp_escape (const gchar *s)
{
  GString *out = g_string_new (NULL);

  for (; s != NULL && *s != '\0'; s++)
    {
      if (*s == '"' || *s == '\\')
        g_string_append_c (out, '\\');
      g_string_append_c (out, *s);
    }
  return g_string_free (out, FALSE);
}

/* Quote S for use inside a JSON string literal (RFC 8259 section 7).
 * UTF-8 passes through; only the two structural characters and the
 * control range are escaped.  A window title with a quote in it used to
 * make `gowl_list_clients' return something no JSON parser accepts.  */
gchar *
cmacs_dispatch_json_escape (const gchar *s)
{
  GString *out = g_string_new (NULL);

  for (; s != NULL && *s != '\0'; s++)
    {
      guchar c = (guchar) *s;
      switch (c)
        {
        case '"':  g_string_append (out, "\\\""); break;
        case '\\': g_string_append (out, "\\\\"); break;
        case '\b': g_string_append (out, "\\b"); break;
        case '\f': g_string_append (out, "\\f"); break;
        case '\n': g_string_append (out, "\\n"); break;
        case '\r': g_string_append (out, "\\r"); break;
        case '\t': g_string_append (out, "\\t"); break;
        default:
          if (c < 0x20)
            g_string_append_printf (out, "\\u%04x", (guint) c);
          else
            g_string_append_c (out, (gchar) c);
        }
    }
  return g_string_free (out, FALSE);
}

/* The org walker behind Edit.GetOrgContent and the MCP
   get_org_content tool.  Entirely org "porcelain" (org-map-entries,
   org-entry-get, org-collect-keywords), so it tracks org-mode's own
   notion of headlines, planning, and the agenda match syntax instead
   of reimplementing a parser.  The flat (LEVEL . ALIST) list is
   rebuilt into a nested tree, then json-encoded.  Runs under dynamic
   binding: the `build' lambda recurses via its dynamically bound
   name. */
static const gchar *org_content_template =
  "(with-current-buffer \"%s\""
  " (require 'org)"
  " (require 'json)"
  " (unless (derived-mode-p 'org-mode)"
  "   (error \"%%s is not an org-mode buffer\" (buffer-name)))"
  " (save-excursion"
  "  (save-restriction"
  "   (widen)"
  "   (let ((max-depth %d)"
  "         (include-body %s)"
  "         (include-props %s)"
  "         (entries nil))"
  "    (org-map-entries"
  "     (lambda ()"
  "      (let* ((comps (org-heading-components))"
  "             (level (nth 0 comps))"
  "             (todo (nth 2 comps))"
  "             (prio (nth 3 comps))"
  "             (title (or (nth 4 comps) \"\"))"
  "             (tags (mapcar #'substring-no-properties"
  "                           (org-get-tags nil t)))"
  "             (sched (org-entry-get nil \"SCHEDULED\"))"
  "             (deadl (org-entry-get nil \"DEADLINE\"))"
  "             (closed (org-entry-get nil \"CLOSED\"))"
  "             (props (and include-props"
  "                         (let (out)"
  "                          (dolist (kv (org-entry-properties"
  "                                       nil 'standard)"
  "                                      (nreverse out))"
  "                           (unless (or (equal (car kv) \"ITEM\")"
  "                                       (equal (car kv) \"FILE\")"
  "                                       (equal (car kv) \"BLOCKED\")"
  "                                       (and (equal (car kv)"
  "                                                   \"CATEGORY\")"
  "                                            (equal (cdr kv)"
  "                                                   \"???\")))"
  "                            (push kv out))))))"
  "             (body (and include-body"
  "                        (save-excursion"
  "                         (let ((limit (save-excursion"
  "                                       (outline-next-heading)"
  "                                       (point))))"
  "                          (org-end-of-meta-data t)"
  "                          (if (>= (point) limit) \"\""
  "                           (string-trim"
  "                            (buffer-substring-no-properties"
  "                             (point) limit))))))))"
  "       (when (or (= max-depth 0) (<= level max-depth))"
  "        (push (cons level"
  "                    (nconc"
  "                     (list (cons 'title"
  "                                 (substring-no-properties title))"
  "                           (cons 'level level))"
  "                     (and todo (list (cons 'todo"
  "                                           (substring-no-properties"
  "                                            todo))))"
  "                     (and prio (list (cons 'priority"
  "                                           (char-to-string prio))))"
  "                     (and tags (list (cons 'tags (vconcat tags))))"
  "                     (and sched (list (cons 'scheduled sched)))"
  "                     (and deadl (list (cons 'deadline deadl)))"
  "                     (and closed (list (cons 'closed closed)))"
  "                     (and props (list (cons 'properties props)))"
  "                     (and body (> (length body) 0)"
  "                          (list (cons 'body body)))))"
  "              entries))))"
  "     %s)"
  "    (setq entries (nreverse entries))"
  "    (let ((remaining entries)"
  "          (build nil))"
  "     (setq build"
  "           (lambda (parent-level)"
  "            (let (nodes)"
  "             (while (and remaining"
  "                         (> (car (car remaining)) parent-level))"
  "              (let* ((e (pop remaining))"
  "                     (lvl (car e))"
  "                     (node (cdr e))"
  "                     (kids (funcall build lvl)))"
  "               (when kids"
  "                (setq node (nconc node"
  "                                  (list (cons 'children"
  "                                              (vconcat kids))))))"
  "               (push node nodes)))"
  "             (nreverse nodes))))"
  "     (let ((tree (funcall build 0))"
  "           (kw (org-collect-keywords"
  "                '(\"TITLE\" \"AUTHOR\" \"DATE\" \"FILETAGS\"))))"
  "      (json-encode"
  "       (nconc"
  "        (list (cons 'buffer (buffer-name)))"
  "        (and (buffer-file-name)"
  "             (list (cons 'file (buffer-file-name))))"
  "        (let ((v (cadr (assoc \"TITLE\" kw))))"
  "         (and v (list (cons 'title v))))"
  "        (let ((v (cadr (assoc \"AUTHOR\" kw))))"
  "         (and v (list (cons 'author v))))"
  "        (let ((v (cadr (assoc \"DATE\" kw))))"
  "         (and v (list (cons 'date v))))"
  "        (let ((v (cadr (assoc \"FILETAGS\" kw))))"
  "         (and v (list (cons 'filetags v))))"
  "        (list (cons 'headlines (vconcat tree)))))))))))";

gchar *
cmacs_dispatch_org_content (const gchar *buffer, const gchar *match,
                            gint max_depth, gboolean include_body,
                            gboolean include_properties,
                            GError **error)
{
  gchar *escaped_buffer;
  gchar *match_form;
  gchar *expr;
  gchar *result;

  escaped_buffer = cmacs_dispatch_lisp_escape (buffer != NULL ? buffer : "");
  if (match != NULL && *match != '\0')
    {
      gchar *escaped_match = cmacs_dispatch_lisp_escape (match);
      match_form = g_strdup_printf ("\"%s\"", escaped_match);
      g_free (escaped_match);
    }
  else
    match_form = g_strdup ("nil");

  expr = g_strdup_printf (org_content_template,
                          escaped_buffer,
                          max_depth > 0 ? max_depth : 0,
                          include_body ? "t" : "nil",
                          include_properties ? "t" : "nil",
                          match_form);
  g_free (escaped_buffer);
  g_free (match_form);

  result = cmacs_dispatch_eval_string (expr, error);
  g_free (expr);
  return result;
}

/* The org-aware insertion behind Edit.InsertOrg and the MCP
   insert_org tool.  Targeting uses org's own resolvers
   (org-find-exact-headline-in-buffer for a bare title anywhere,
   org-find-olp for slash paths); missing path components are created
   bottom-up when CREATE.  The child-heading star count derives from
   the live target level, which is why this runs in the editor rather
   than in the client.  %s placeholders are filled with lisp-escaped
   values; %% survives printf as a literal % for elisp format. */
static const gchar *org_insert_template =
  "(with-current-buffer (if (string= \"%s\" \"\")"
  "                         (current-buffer) \"%s\")"
  " (require 'org)"
  " (unless (derived-mode-p 'org-mode)"
  "   (error \"%%s is not an org-mode buffer\" (buffer-name)))"
  " (save-excursion"
  "  (let ((heading \"%s\")"
  "        (do-create %s)"
  "        (where \"%s\")"
  "        (wrap \"%s\")"
  "        (lang \"%s\")"
  "        (drawer \"%s\")"
  "        (child \"%s\")"
  "        (todo \"%s\")"
  "        (tags \"%s\")"
  "        (stamp %s)"
  "        (body (string-trim-right \"%s\" \"\\n+\"))"
  "        (target-level 0))"
  "   (if (string= heading \"\")"
  "       (cond ((string= where \"top\") (goto-char (point-min)))"
  "             ((string= where \"point\") nil)"
  "             (t (goto-char (point-max))))"
  "     (let* ((comps (split-string heading \"/\" t))"
  "            (m (or (and (= (length comps) 1)"
  "                        (org-find-exact-headline-in-buffer"
  "                         (car comps) (current-buffer)))"
  "                   (ignore-errors"
  "                    (org-find-olp comps (current-buffer))))))"
  "      (when (and (not m) (not do-create))"
  "        (error \"heading not found: %%s\" heading))"
  "      (unless m"
  "       (let ((k (1- (length comps))) (pm nil))"
  "        (while (and (> k 0)"
  "                    (not (setq pm (ignore-errors"
  "                                   (org-find-olp"
  "                                    (seq-take comps k)"
  "                                    (current-buffer))))))"
  "         (setq k (1- k)))"
  "        (if pm (progn (goto-char pm) (org-end-of-subtree t t))"
  "          (goto-char (point-max)))"
  "        (unless (bolp) (insert \"\\n\"))"
  "        (let ((lvl (1+ k)))"
  "         (dolist (c (seq-drop comps k))"
  "          (insert (make-string lvl ?*) \" \" c \"\\n\")"
  "          (setq lvl (1+ lvl))))"
  "        (setq m (org-find-olp comps (current-buffer)))))"
  "      (goto-char m)"
  "      (setq target-level (org-current-level))"
  "      (cond"
  "       ((string= where \"top\") (org-end-of-meta-data t))"
  "       ((string= where \"subtree-end\") (org-end-of-subtree t t))"
  "       (t"
  "        (let ((end (save-excursion (org-end-of-subtree t t)"
  "                                   (point))))"
  "         (org-end-of-meta-data t)"
  "         (if (re-search-forward org-heading-regexp end t)"
  "             (goto-char (match-beginning 0))"
  "           (goto-char end)))))))"
  "   (when stamp"
  "    (setq body (concat (format-time-string"
  "                        \"[%%Y-%%m-%%d %%a %%H:%%M]\")"
  "                       \"\\n\" body)))"
  "   (cond"
  "    ((string= wrap \"\") nil)"
  "    ((string= wrap \"src\")"
  "     (setq body (concat \"#+begin_src\""
  "                        (if (string= lang \"\") \"\""
  "                          (concat \" \" lang))"
  "                        \"\\n\" body \"\\n#+end_src\")))"
  "    (t"
  "     (setq body (concat \"#+begin_\" wrap \"\\n\" body"
  "                        \"\\n#+end_\" wrap))))"
  "   (unless (string= drawer \"\")"
  "    (setq body (concat \":\" (upcase drawer) \":\\n\" body"
  "                       \"\\n:END:\")))"
  "   (unless (string= child \"\")"
  "    (setq body (concat (make-string (1+ target-level) ?*) \" \""
  "                       (if (string= todo \"\") \"\""
  "                         (concat todo \" \"))"
  "                       child"
  "                       (if (string= tags \"\") \"\""
  "                         (concat \" :\" tags \":\"))"
  "                       \"\\n\" body)))"
  "   (unless (bolp) (insert \"\\n\"))"
  "   (insert body)"
  "   (unless (bolp) (insert \"\\n\"))"
  "   (format \"inserted %%d chars%%s\" (length body)"
  "           (if (string= heading \"\") \"\""
  "             (format \" under %%s\" heading))))))";

gchar *
cmacs_dispatch_org_insert (const gchar *buffer, const gchar *text,
                           const gchar *heading, const gchar *position,
                           const gchar *wrap, const gchar *lang,
                           const gchar *drawer, const gchar *child,
                           const gchar *todo, const gchar *tags,
                           gboolean create, gboolean timestamp,
                           GError **error)
{
  gchar *e_buffer, *e_heading, *e_position, *e_wrap, *e_lang;
  gchar *e_drawer, *e_child, *e_todo, *e_tags, *e_text;
  gchar *expr;
  gchar *result;

  e_buffer = cmacs_dispatch_lisp_escape (buffer != NULL ? buffer : "");
  e_heading = cmacs_dispatch_lisp_escape (heading != NULL ? heading : "");
  e_position = cmacs_dispatch_lisp_escape (position != NULL ? position : "");
  e_wrap = cmacs_dispatch_lisp_escape (wrap != NULL ? wrap : "");
  e_lang = cmacs_dispatch_lisp_escape (lang != NULL ? lang : "");
  e_drawer = cmacs_dispatch_lisp_escape (drawer != NULL ? drawer : "");
  e_child = cmacs_dispatch_lisp_escape (child != NULL ? child : "");
  e_todo = cmacs_dispatch_lisp_escape (todo != NULL ? todo : "");
  e_tags = cmacs_dispatch_lisp_escape (tags != NULL ? tags : "");
  e_text = cmacs_dispatch_lisp_escape (text != NULL ? text : "");

  expr = g_strdup_printf (org_insert_template,
                          e_buffer, e_buffer,
                          e_heading,
                          create ? "t" : "nil",
                          e_position,
                          e_wrap, e_lang, e_drawer,
                          e_child, e_todo, e_tags,
                          timestamp ? "t" : "nil",
                          e_text);
  g_free (e_buffer);
  g_free (e_heading);
  g_free (e_position);
  g_free (e_wrap);
  g_free (e_lang);
  g_free (e_drawer);
  g_free (e_child);
  g_free (e_todo);
  g_free (e_tags);
  g_free (e_text);

  result = cmacs_dispatch_eval_string (expr, error);
  g_free (expr);
  return result;
}

/* Both through the guarded call, so neither can prompt: `find-file' on a
   file with unsafe local variables, or one another Emacs has locked,
   asked its question in a recursive edit under the GLib dispatch and
   wedged the editor.  Such a file now reports an error in *Messages*. */
void
cmacs_dispatch_find_file (const gchar *path)
{
  cmacs_dispatch_safe_call1 (intern ("find-file"), build_string (path));
}

/* TEXT is the client's, not a format string.  */
void
cmacs_dispatch_message (const gchar *text)
{
  cmacs_dispatch_safe_call2 (intern ("message"), build_string ("%s"),
                             build_string (text));
}

gboolean
cmacs_dispatch_gi_require (const gchar *ns, const gchar *ver,
                           GError **error)
{
  Lisp_Object form, result;

  form = list3 (intern ("gi-require"),
                build_string (ns), build_string (ver));
  result = dispatch_safe_eval (form);

  if (dispatch_result_is_error (result))
    {
      g_autofree gchar *msg = dispatch_error_message (result);
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1, "%s", msg);
      return FALSE;
    }

  return !NILP (result);
}

/* SPEC is (NS FUNC ARG-STRING...).  Each argument string is read as one
   Lisp expression, then (gi-call NS FUNC ARG...) is evaluated and the
   value printed -- all inside the guard, see
   dispatch_read_eval_print_body.  */
static Lisp_Object
dispatch_gi_call_body (Lisp_Object spec)
{
  Lisp_Object ns = XCAR (spec);
  Lisp_Object func = XCAR (XCDR (spec));
  Lisp_Object tail = XCDR (XCDR (spec));
  Lisp_Object args = Qnil;

  for (; CONSP (tail); tail = XCDR (tail))
    args = Fcons (Fcar (Fread_from_string (XCAR (tail), Qnil, Qnil)), args);
  args = Fnreverse (args);

  return Fprin1_to_string (Feval (Fcons (intern ("gi-call"),
                                         Fcons (ns, Fcons (func, args))),
                                  Qnil),
                           Qnil, Qnil);
}

gchar *
cmacs_dispatch_gi_call (const gchar *ns, const gchar *func,
                        const gchar *const *args, gint n_args,
                        GError **error)
{
  Lisp_Object args_list, spec;
  gint i;

  /* The argument strings are Lisp source from the client; they are read
     inside the guard (dispatch_gi_call_body), not here, for the reason
     dispatch_read_eval_print_body gives. */
  args_list = Qnil;
  for (i = n_args - 1; i >= 0; i--)
    args_list = Fcons (build_string (args[i] ? args[i] : "nil"), args_list);

  spec = Fcons (build_string (ns),
                Fcons (build_string (func), args_list));
  return dispatch_guarded_text (dispatch_gi_call_body, spec, error);
}

gchar **
cmacs_dispatch_gi_list_functions (const gchar *ns)
{
  Lisp_Object form, result, tail;
  GPtrArray *arr;

  form = list2 (intern ("gi-list-functions"), build_string (ns));
  result = dispatch_safe_eval (form);

  arr = g_ptr_array_new ();
  if (!dispatch_result_is_error (result))
    {
      tail = result;
      while (CONSP (tail))
        {
          Lisp_Object s = XCAR (tail);
          if (STRINGP (s))
            g_ptr_array_add (arr, cmacs_dispatch_string_to_utf8 (s));
          tail = XCDR (tail);
        }
    }
  g_ptr_array_add (arr, NULL);
  return (gchar **)g_ptr_array_free (arr, FALSE);
}

/* ── Gowl dispatch (direct C API, no elisp round-trip) ────────────── */

#ifdef HAVE_CMACS_GOWL

/* gowl.h and extern cmacs_gowl_compositor provided by cmacs-eval-dispatch.h */

#define GOWL_DISPATCH_CHECK()                                       \
  do { if (cmacs_gowl_compositor == NULL) {                         \
    g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,             \
                 "Gowl compositor not running");                    \
    return NULL;                                                    \
  }} while (0)

/* Resolve a monitor by output name. */
static GowlMonitor *
dispatch_resolve_monitor (const gchar *name, GError **error)
{
  GList *monitors, *l;
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    {
      GowlMonitor *m = GOWL_MONITOR (l->data);
      if (g_strcmp0 (gowl_monitor_get_name (m), name) == 0)
        return m;
    }
  g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
               "No monitor named \"%s\"", name);
  return NULL;
}

gchar *
cmacs_dispatch_gowl_list_clients (GError **error)
{
  GList *clients, *l;
  GString *buf;

  GOWL_DISPATCH_CHECK ();

  /* The live client list, which the dispatch thread edits on every
     map and unmap; walked under the lock like every other reader on
     Emacs's thread (see the DEFUN audit in cmacs-gowl.c).  */
  cmacs_gowl_lock ();
  buf = g_string_new ("[");
  clients = gowl_compositor_get_clients (cmacs_gowl_compositor);
  for (l = clients; l != NULL; l = l->next)
    {
      GowlClient *c = GOWL_CLIENT (l->data);
      gint x, y, w, h;
      gowl_client_get_geometry (c, &x, &y, &w, &h);

      g_autofree gchar *jt =
        cmacs_dispatch_json_escape (gowl_client_get_title (c));
      g_autofree gchar *ja =
        cmacs_dispatch_json_escape (gowl_client_get_app_id (c));

      if (l != clients) g_string_append_c (buf, ',');
      g_string_append_printf (buf,
        "{\"id\":%u,\"title\":\"%s\",\"app-id\":\"%s\","
        "\"tags\":%u,\"floating\":%s,\"fullscreen\":%s,"
        "\"pid\":%d,\"geometry\":[%d,%d,%d,%d]}",
        gowl_client_get_id (c), jt, ja,
        gowl_client_get_tags (c),
        gowl_client_get_floating (c) ? "true" : "false",
        gowl_client_get_fullscreen (c) ? "true" : "false",
        gowl_client_get_pid (c),
        x, y, w, h);
    }
  g_string_append_c (buf, ']');
  cmacs_gowl_unlock ();
  return g_string_free (buf, FALSE);
}

gchar *
cmacs_dispatch_gowl_focused_client (GError **error)
{
  GowlClient *c;
  gint x, y, w, h;
  g_autofree gchar *jt = NULL, *ja = NULL;
  gchar *out;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  c = gowl_compositor_get_focused_client (cmacs_gowl_compositor);
  if (c == NULL)
    {
      cmacs_gowl_unlock ();
      return g_strdup ("nil");
    }

  gowl_client_get_geometry (c, &x, &y, &w, &h);
  jt = cmacs_dispatch_json_escape (gowl_client_get_title (c));
  ja = cmacs_dispatch_json_escape (gowl_client_get_app_id (c));
  out = g_strdup_printf (
    "{\"id\":%u,\"title\":\"%s\",\"app-id\":\"%s\","
    "\"tags\":%u,\"floating\":%s,\"pid\":%d,"
    "\"geometry\":[%d,%d,%d,%d]}",
    gowl_client_get_id (c), jt, ja,
    gowl_client_get_tags (c),
    gowl_client_get_floating (c) ? "true" : "false",
    gowl_client_get_pid (c),
    x, y, w, h);
  cmacs_gowl_unlock ();
  return out;
}

gchar *
cmacs_dispatch_gowl_spawn (const gchar *command, GError **error)
{
  GPid pid = 0;
  gboolean ok;

  GOWL_DISPATCH_CHECK ();

  /* Same path as the `gowl-spawn' DEFUN: parse the command line into
     argv and set WAYLAND_DISPLAY (and the toolkit hints) in the child's
     environment.  The previous "WAYLAND_DISPLAY=x cmd" string handed to
     g_spawn_command_line_async never worked -- that function does not
     use a shell, so it tried to exec a program named WAYLAND_DISPLAY=x
     and every Spawn over bacon, D-Bus and MCP failed.  */
  cmacs_gowl_lock ();
  ok = cmacs_gowl_spawn_command (command, &pid, error);
  cmacs_gowl_unlock ();
  if (!ok)
    return NULL;

  return g_strdup_printf ("%ld", (long) pid);
}

gchar *
cmacs_dispatch_gowl_list_monitors (GError **error)
{
  GList *monitors, *l;
  GString *buf;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  buf = g_string_new ("[");
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    {
      GowlMonitor *m = GOWL_MONITOR (l->data);
      GowlOutputMode *cur;
      gint x, y, w, h;
      gowl_monitor_get_geometry (m, &x, &y, &w, &h);

      g_autofree gchar *jn =
        cmacs_dispatch_json_escape (gowl_monitor_get_name (m));
      g_autofree gchar *jl =
        cmacs_dispatch_json_escape (gowl_monitor_get_layout_symbol (m));

      if (l != monitors) g_string_append_c (buf, ',');
      g_string_append_printf (buf,
        "{\"name\":\"%s\",\"mfact\":%.2f,\"nmaster\":%d,"
        "\"tags\":%u,\"layout\":\"%s\","
        "\"enabled\":%s,\"scale\":%.2f,\"transform\":%d,",
        jn,
        gowl_monitor_get_mfact (m),
        gowl_monitor_get_nmaster (m),
        gowl_monitor_get_tags (m),
        jl,
        gowl_monitor_get_enabled (m) ? "true" : "false",
        gowl_monitor_get_scale (m),
        gowl_monitor_get_transform (m));

      cur = gowl_monitor_get_current_mode (m);
      if (cur != NULL)
        {
          g_string_append_printf (buf,
            "\"current_mode\":{\"width\":%d,\"height\":%d,"
            "\"refresh_mhz\":%d},",
            cur->width, cur->height, cur->refresh_mhz);
          gowl_output_mode_free (cur);
        }
      else
        g_string_append (buf, "\"current_mode\":null,");

      g_string_append_printf (buf,
        "\"geometry\":[%d,%d,%d,%d]}",
        x, y, w, h);
    }
  g_string_append_c (buf, ']');
  cmacs_gowl_unlock ();
  return g_string_free (buf, FALSE);
}

gchar *
cmacs_dispatch_gowl_add_keybind (const gchar *key, gint action,
                                  const gchar *arg, const gchar *desc,
                                  GError **error)
{
  GowlConfig *config;
  guint modifiers, keysym;

  GOWL_DISPATCH_CHECK ();

  /* These run on Emacs's thread, like the gowl DEFUNs, so they are
     serialised against the dispatch thread the same way: it holds
     this lock for the length of each dispatch.  Plain lock/unlock is
     enough here -- nothing in this file signals, so there is no
     longjmp to unwind past.  */
  cmacs_gowl_lock ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      cmacs_gowl_unlock ();
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "No gowl config loaded");
      return NULL;
    }

  if (!gowl_keybind_parse (key, &modifiers, &keysym))
    {
      cmacs_gowl_unlock ();
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Invalid key string: %s", key);
      return NULL;
    }

  gowl_config_add_keybind_full (config, modifiers, keysym, action,
                                 arg, desc);
  cmacs_gowl_unlock ();
  return g_strdup ("t");
}

gchar *
cmacs_dispatch_gowl_run_keybind (const gchar *key, GError **error)
{
  guint modifiers, keysym;
  gboolean ran;

  GOWL_DISPATCH_CHECK ();

  if (!gowl_keybind_parse (key, &modifiers, &keysym))
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Invalid key string: %s", key);
      return NULL;
    }

  /* Runs the bind, which is NOT what the input-injection calls do:
     those hand a key to the focused client and never consult the
     keybind table.  Under the gowl lock: a bind is a whole compositor
     action, the same one the dispatch thread runs for a real press. */
  cmacs_gowl_lock ();
  ran = gowl_compositor_dispatch_keybind (cmacs_gowl_compositor,
                                          modifiers, keysym);
  cmacs_gowl_unlock ();
  return g_strdup (ran ? "t" : "nil");
}

/* A macro by name, through Elisp rather than straight at the module:
   `cmacs-gowl-macro-rpc-run' loads the opt-in module on first use,
   pushes the cmacs settings and installs the Elisp macros -- exactly
   what any other first use does -- and only then runs NAME.  No gowl
   call is made from here, so there is no lock to take: the Lisp side
   reaches the compositor through `gowl-run-command', which holds it.
   Every argument is spliced into the form through
   cmacs_dispatch_lisp_escape, and the reply is the module's line, never
   a signal.  */
gchar *
cmacs_dispatch_gowl_run_macro (const gchar *name,
                               const gchar * const *args,
                               GError **error)
{
  g_autoptr (GString) form = NULL;
  g_autofree gchar *e_name = NULL;
  guint i;

  GOWL_DISPATCH_CHECK ();
  if (name == NULL || name[0] == '\0')
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "RunMacro needs a macro name");
      return NULL;
    }

  e_name = cmacs_dispatch_lisp_escape (name);
  form = g_string_new (NULL);
  g_string_append_printf (form,
                          "(progn (require 'cmacs-gowl-macro)"
                          " (cmacs-gowl-macro-rpc-run \"%s\" \"dbus\" (list",
                          e_name);
  for (i = 0; args != NULL && args[i] != NULL; i++)
    {
      g_autofree gchar *e_arg = cmacs_dispatch_lisp_escape (args[i]);

      g_string_append_printf (form, " \"%s\"", e_arg);
    }
  g_string_append (form, ")))");
  return cmacs_dispatch_eval_string (form->str, error);
}

/* Input broadcasting, through Elisp for the same reasons as a macro
   (above): `cmacs-gowl-broadcast-rpc' loads the opt-in module and the
   cmacs settings on first use and never signals.  No gowl call from
   here, so no lock; the Lisp side reaches the compositor through
   `gowl-run-command', which takes it.  VERB is checked against the
   short list before it goes anywhere near a form. */
gchar *
cmacs_dispatch_gowl_broadcast (const gchar *verb, GError **error)
{
  static const gchar * const verbs[] = {
    "status", "list", "on", "off", "toggle", "panic", NULL
  };
  g_autofree gchar *form = NULL;

  GOWL_DISPATCH_CHECK ();
  if (verb == NULL || !g_strv_contains (verbs, verb))
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Broadcast takes status, list, on, off, toggle or panic");
      return NULL;
    }
  form = g_strdup_printf ("(progn (require 'cmacs-gowl-broadcast)"
                          " (cmacs-gowl-broadcast-rpc \"%s\"))", verb);
  return cmacs_dispatch_eval_string (form, error);
}

/* The floating desktop, through Elisp like broadcast (above): no gowl
   call from here, so no lock -- `gowl-run-command' on the Lisp side
   takes it.  VERB is checked against the short list before anything is
   built; ARGS is spliced only escaped (cmacs_dispatch_lisp_escape) and
   must be one line, since the module's command framing is a line. */
gchar *
cmacs_dispatch_gowl_floatdesk (const gchar *verb, const gchar *args,
                               GError **error)
{
  static const gchar * const verbs[] = {
    "status", "toggle", "on", "off", "default", "minimize", "restore",
    "maximize", "snap", "dock-position", "dock-autohide", "dock-pin",
    "dock-unpin", "dock-launch", "dock-activate", "dock-apps",
    "dock-status", NULL
  };
  g_autofree gchar *form = NULL;
  g_autofree gchar *escaped = NULL;

  GOWL_DISPATCH_CHECK ();
  if (verb == NULL || !g_strv_contains (verbs, verb))
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Floatdesk takes status, toggle, on, off, default, "
                   "minimize, restore, maximize, snap or dock-*");
      return NULL;
    }
  if (args != NULL && strpbrk (args, "\n\r") != NULL)
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Floatdesk arguments must be one line");
      return NULL;
    }
  escaped = cmacs_dispatch_lisp_escape (args);
  form = g_strdup_printf ("(progn (require 'cmacs-gowl-floatdesk)"
                          " (cmacs-gowl-floatdesk-rpc \"%s\" \"%s\"))",
                          verb, escaped);
  return cmacs_dispatch_eval_string (form, error);
}

/* Hotkeys, through Elisp like floatdesk (above): no gowl call from
   here, so no lock -- `gowl-run-command' on the Lisp side takes it.
   VERB is checked against the whitelist before anything is built (the
   same list as `cmacs-gowl-hotkey--rpc-verbs'); ARGS is spliced only
   escaped (cmacs_dispatch_lisp_escape) and must be one line, since the
   module's command framing is a line. */
gchar *
cmacs_dispatch_gowl_hotkey (const gchar *verb, const gchar *args,
                            GError **error)
{
  static const gchar * const verbs[] = {
    "status", "list", "problems", "add", "remove", "enable", "disable",
    "toggle", "fire", "suspend", "mode", "send", "send-text", "call",
    "history", "keystate", "capslock", "numlock", "timers", "functions",
    "contexts", "reload", "cancel", "help", NULL
  };
  g_autofree gchar *form = NULL;
  g_autofree gchar *escaped = NULL;

  GOWL_DISPATCH_CHECK ();
  if (verb == NULL || !g_strv_contains (verbs, verb))
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Hotkey takes status, list, problems, add, remove, "
                   "enable, disable, toggle, fire, suspend, mode, send, "
                   "send-text, call, history, keystate, capslock, numlock, "
                   "timers, functions, contexts, reload, cancel or help");
      return NULL;
    }
  if (args != NULL && strpbrk (args, "\n\r") != NULL)
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Hotkey arguments must be one line");
      return NULL;
    }
  escaped = cmacs_dispatch_lisp_escape (args);
  form = g_strdup_printf ("(progn (require 'cmacs-gowl-hotkey)"
                          " (cmacs-gowl-hotkey-rpc \"%s\" \"%s\"))",
                          verb, escaped);
  return cmacs_dispatch_eval_string (form, error);
}

gchar *
cmacs_dispatch_gowl_list_keybinds (GError **error)
{
  GowlConfig *config;
  GArray *keybinds;
  GString *buf;
  guint i;

  GOWL_DISPATCH_CHECK ();

  /* Held across the whole walk: the array and its strings belong to
     the config, so a reload must not free them mid-loop.  */
  cmacs_gowl_lock ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      cmacs_gowl_unlock ();
      return g_strdup ("[]");
    }

  keybinds = gowl_config_get_keybinds (config);
  buf = g_string_new ("[");
  for (i = 0; i < keybinds->len; i++)
    {
      GowlKeybindEntry *kb = &g_array_index (keybinds, GowlKeybindEntry, i);
      gchar *key_str = gowl_keybind_to_string (kb->modifiers, kb->keysym);
      const gchar *nick = cmacs_gowl_action_to_name (kb->action);

      g_autofree gchar *jk = cmacs_dispatch_json_escape (key_str);
      g_autofree gchar *jarg = cmacs_dispatch_json_escape (kb->arg);
      g_autofree gchar *jdesc = cmacs_dispatch_json_escape (kb->desc);

      if (i > 0) g_string_append_c (buf, ',');
      /* "action" is the nick ("kill-client"), matching what a config
         and Fgowl_list_keybinds say.  It used to be the raw enum
         integer, which meant a caller had to know the C enum order to
         make any sense of the answer.  An action gowl does not know
         still reports its number rather than vanishing. */
      g_string_append_printf (buf, "{\"key\":\"%s\",\"action\":", jk);
      if (nick != NULL)
        g_string_append_printf (buf, "\"%s\"", nick);
      else
        g_string_append_printf (buf, "%d", kb->action);
      g_string_append_printf (buf, ",\"arg\":\"%s\",\"desc\":", jarg);
      if (kb->desc != NULL)
        g_string_append_printf (buf, "\"%s\"}", jdesc);
      else
        g_string_append (buf, "null}");
      g_free (key_str);
    }
  g_string_append_c (buf, ']');
  cmacs_gowl_unlock ();
  return g_string_free (buf, FALSE);
}

gchar *
cmacs_dispatch_gowl_add_rule (const gchar *app_id, const gchar *title,
                               guint32 tags, gboolean floating,
                               gint monitor, GError **error)
{
  GowlConfig *config;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      cmacs_gowl_unlock ();
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "No gowl config loaded");
      return NULL;
    }

  gowl_config_add_rule (config, app_id, title, tags, floating, monitor);
  cmacs_gowl_unlock ();
  return g_strdup ("t");
}

/* The monitor the three below act on is the one the DEFUNs take for a
   nil MONITOR, the focused one.  It used to be the head of the monitor
   list, which is the output that was plugged in first.  Each re-tiles, or
   the change stays unseen until something else does.  */

gchar *
cmacs_dispatch_gowl_set_mfact (gdouble mfact, GError **error)
{
  GowlMonitor *mon;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  mon = cmacs_gowl_focused_monitor ();
  if (mon != NULL)
    {
      gowl_monitor_set_mfact (mon, mfact);
      gowl_compositor_arrange (cmacs_gowl_compositor, mon);
    }
  cmacs_gowl_unlock ();
  return g_strdup (mon != NULL ? "t" : "nil");
}

gchar *
cmacs_dispatch_gowl_set_nmaster (gint n, GError **error)
{
  GowlMonitor *mon;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  mon = cmacs_gowl_focused_monitor ();
  if (mon != NULL)
    {
      gowl_monitor_set_nmaster (mon, n);
      gowl_compositor_arrange (cmacs_gowl_compositor, mon);
    }
  cmacs_gowl_unlock ();
  return g_strdup (mon != NULL ? "t" : "nil");
}

gchar *
cmacs_dispatch_gowl_view_tags (guint32 tagmask, GError **error)
{
  GowlMonitor *mon;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  mon = cmacs_gowl_focused_monitor ();
  if (mon != NULL)
    gowl_compositor_view_tags (cmacs_gowl_compositor, mon, tagmask);
  cmacs_gowl_unlock ();
  return g_strdup (mon != NULL ? "t" : "nil");
}

/* The D-Bus `Lock' method, `emacsctl compositor lock', bacon's
   `GowlLock' and podomation's `lock' action.  Through the real lock
   path, the one `gowl-lock' and the lock key take: setting the
   compositor's `locked' flag directly started no lock program and told
   no lock handler, so the screen sealed with no password prompt, every
   key was swallowed, and the session could only be opened from another
   VT.  */
gchar *
cmacs_dispatch_gowl_lock (GError **error)
{
  gboolean ok;

  GOWL_DISPATCH_CHECK ();
  cmacs_gowl_lock ();
  ok = cmacs_gowl_lock_session (error);
  cmacs_gowl_unlock ();
  return ok ? g_strdup ("t") : NULL;
}

/* Refused, always.  This is what the D-Bus `Unlock' method, the
   emacsctl `compositor unlock' verb, bacon's `GowlUnlock' and
   podomation's `unlock' action run, and every one of them is reachable
   by any process of the user's -- a Flatpak app with the session bus, a
   script -- without the password.  Opening a locked screen that way is
   the hole gowl closed on its own socket (no `unlock' command there
   either).  The session opens through the lock program's own
   authentication, or through `gowl-unlock' run by the user in Emacs,
   which refuses the RPC contexts too.  The function stays so the
   callers get a clear error instead of an unknown method.  */
gchar *
cmacs_dispatch_gowl_unlock (GError **error)
{
  g_set_error_literal (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                       "Unlocking is not available over RPC; unlock with "
                       "your password at the lock screen");
  return NULL;
}

gchar *
cmacs_dispatch_gowl_reload_config (GError **error)
{
  GowlConfig *config;
  gboolean ok = FALSE;

  GOWL_DISPATCH_CHECK ();

  /* The load rewrites the config in place while the dispatch thread
     may be reading it, and applying the monitor overrides touches
     live outputs; both belong under the lock.  */
  cmacs_gowl_lock ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    g_set_error_literal (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                         "No gowl config loaded");
  else
    ok = gowl_config_load_yaml_from_search_path (config, error);
  /* Apply per-output YAML overrides (transform/scale/mode/...)
   * to live monitors so the reload's effect is visible without
   * a compositor restart. */
  if (ok)
    gowl_compositor_apply_monitor_configs (cmacs_gowl_compositor);
  cmacs_gowl_unlock ();

  /* A file that does not load is the caller's to know about; this used
     to answer "t" for it.  */
  return ok ? g_strdup ("t") : NULL;
}

/* ── Input recording ─────────────────────────────────────────────── */

/* The recorder is created with the compositor, so a NULL here means
 * gowl itself is not running rather than that recording is off; the
 * two answers must not read the same. */
static GowlInputRecorder *
dispatch_recorder (GError **error)
{
  GowlInputRecorder *rec;

  if (cmacs_gowl_compositor == NULL)
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Gowl compositor not running");
      return NULL;
    }

  cmacs_gowl_lock ();
  rec = gowl_compositor_get_input_recorder (cmacs_gowl_compositor);
  cmacs_gowl_unlock ();
  if (rec == NULL)
    g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                 "Gowl has no input recorder");

  return rec;
}

gchar *
cmacs_dispatch_gowl_start_recording (guint max_seconds,
                                     guint max_events,
                                     GError **error)
{
  GowlInputRecorder *rec;
  g_autofree gchar *token = NULL;
  gchar *out;

  rec = dispatch_recorder (error);
  if (rec == NULL)
    return NULL;

  /* The recorder is fed by the dispatch thread on every input event
   * and has no lock of its own; the compositor lock is the one that
   * serialises these calls against it. */
  cmacs_gowl_lock ();
  token = gowl_input_recorder_start (rec, max_seconds, max_events, error);
  if (token == NULL)
    {
      cmacs_gowl_unlock ();
      return NULL;
    }

  /* The status payload carries the token along with the limits and the
   * standing caveat about what suppression can and cannot see, so the
   * caller gets the handle and the guard's reach in one reply. */
  out = gowl_input_recorder_status (rec);
  cmacs_gowl_unlock ();
  return out;
}

gchar *
cmacs_dispatch_gowl_drain_recording (const gchar *token, GError **error)
{
  GowlInputRecorder *rec;
  gchar *out;

  rec = dispatch_recorder (error);
  if (rec == NULL)
    return NULL;

  cmacs_gowl_lock ();
  out = gowl_input_recorder_drain (rec, token, error);
  cmacs_gowl_unlock ();
  return out;
}

gchar *
cmacs_dispatch_gowl_stop_recording (const gchar *token, GError **error)
{
  GowlInputRecorder *rec;
  gchar *out;

  rec = dispatch_recorder (error);
  if (rec == NULL)
    return NULL;

  cmacs_gowl_lock ();
  out = gowl_input_recorder_stop (rec, token, error);
  cmacs_gowl_unlock ();
  return out;
}

gchar *
cmacs_dispatch_gowl_recording_status (GError **error)
{
  GowlInputRecorder *rec;
  gchar *out;

  rec = dispatch_recorder (error);
  if (rec == NULL)
    return NULL;

  cmacs_gowl_lock ();
  out = gowl_input_recorder_status (rec);
  cmacs_gowl_unlock ();
  return out;
}

gchar *
cmacs_dispatch_gowl_config_get (const gchar *property, GError **error)
{
  GowlConfig *config;
  gchar *out = NULL;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      cmacs_gowl_unlock ();
      return g_strdup ("nil");
    }

  /* One exit instead of a return per property, so the unlock cannot
     be forgotten when another property is added here.  */
  if (g_strcmp0 (property, "border-width") == 0)
    out = g_strdup_printf ("%d", gowl_config_get_border_width (config));
  else if (g_strcmp0 (property, "terminal") == 0)
    out = g_strdup (gowl_config_get_terminal (config) ? : "");
  else if (g_strcmp0 (property, "mfact") == 0)
    out = g_strdup_printf ("%.2f", gowl_config_get_mfact (config));
  else if (g_strcmp0 (property, "nmaster") == 0)
    out = g_strdup_printf ("%d", gowl_config_get_nmaster (config));
  else if (g_strcmp0 (property, "tag-count") == 0)
    out = g_strdup_printf ("%d", gowl_config_get_tag_count (config));
  cmacs_gowl_unlock ();

  if (out == NULL)
    g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                 "Unknown config property: %s", property);
  return out;
}

gchar *
cmacs_dispatch_gowl_find_client (const gchar *pattern, const gchar *by,
                                  GError **error)
{
  GowlClient *c;
  gint x, y, w, h;
  g_autofree gchar *jt = NULL, *ja = NULL;
  gchar *out;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  if (g_strcmp0 (by, "title") == 0)
    c = gowl_compositor_find_client_by_title (cmacs_gowl_compositor,
                                               pattern);
  else
    c = gowl_compositor_find_client_by_app_id (cmacs_gowl_compositor,
                                                pattern);

  if (c == NULL)
    {
      cmacs_gowl_unlock ();
      return g_strdup ("nil");
    }

  gowl_client_get_geometry (c, &x, &y, &w, &h);
  jt = cmacs_dispatch_json_escape (gowl_client_get_title (c));
  ja = cmacs_dispatch_json_escape (gowl_client_get_app_id (c));
  out = g_strdup_printf (
    "{\"id\":%u,\"title\":\"%s\",\"app-id\":\"%s\","
    "\"tags\":%u,\"geometry\":[%d,%d,%d,%d]}",
    gowl_client_get_id (c), jt, ja,
    gowl_client_get_tags (c),
    x, y, w, h);
  cmacs_gowl_unlock ();
  return out;
}

/* ── Monitor management dispatch ─────────────────────────────────── */

static const char *transform_names[] = {
  "normal", "90", "180", "270",
  "flipped", "flipped-90", "flipped-180", "flipped-270"
};

gchar *
cmacs_dispatch_gowl_monitor_info (const gchar *name, GError **error)
{
  GowlMonitor *m;
  GowlOutputMode *cur;
  GList *modes, *ml;
  GString *buf;
  gint x, y, w, h;
  g_autofree gchar *jn = NULL, *jl = NULL;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  m = dispatch_resolve_monitor (name, error);
  if (m == NULL)
    {
      cmacs_gowl_unlock ();
      return NULL;
    }

  gowl_monitor_get_geometry (m, &x, &y, &w, &h);

  jn = cmacs_dispatch_json_escape (gowl_monitor_get_name (m));
  jl = cmacs_dispatch_json_escape (gowl_monitor_get_layout_symbol (m));
  buf = g_string_new ("{");
  g_string_append_printf (buf,
    "\"name\":\"%s\",\"mfact\":%.2f,\"nmaster\":%d,"
    "\"tags\":%u,\"layout\":\"%s\","
    "\"enabled\":%s,\"scale\":%.2f,\"transform\":\"%s\","
    "\"geometry\":[%d,%d,%d,%d],",
    jn,
    gowl_monitor_get_mfact (m),
    gowl_monitor_get_nmaster (m),
    gowl_monitor_get_tags (m),
    jl,
    gowl_monitor_get_enabled (m) ? "true" : "false",
    gowl_monitor_get_scale (m),
    transform_names[gowl_monitor_get_transform (m) & 7],
    x, y, w, h);

  /* current_mode */
  cur = gowl_monitor_get_current_mode (m);
  if (cur != NULL)
    {
      g_string_append_printf (buf,
        "\"current_mode\":{\"width\":%d,\"height\":%d,"
        "\"refresh_mhz\":%d},",
        cur->width, cur->height, cur->refresh_mhz);
      gowl_output_mode_free (cur);
    }
  else
    g_string_append (buf, "\"current_mode\":null,");

  /* modes array */
  g_string_append (buf, "\"modes\":[");
  modes = gowl_monitor_get_modes (m);
  for (ml = modes; ml != NULL; ml = ml->next)
    {
      GowlOutputMode *om = (GowlOutputMode *)ml->data;
      if (ml != modes) g_string_append_c (buf, ',');
      g_string_append_printf (buf,
        "{\"width\":%d,\"height\":%d,\"refresh_mhz\":%d}",
        om->width, om->height, om->refresh_mhz);
      gowl_output_mode_free (om);
    }
  g_list_free (modes);
  g_string_append (buf, "]}");

  cmacs_gowl_unlock ();
  return g_string_free (buf, FALSE);
}

gchar *
cmacs_dispatch_gowl_monitor_modes (const gchar *name, GError **error)
{
  GowlMonitor *m;
  GList *modes, *l;
  GString *buf;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  m = dispatch_resolve_monitor (name, error);
  if (m == NULL)
    {
      cmacs_gowl_unlock ();
      return NULL;
    }

  buf = g_string_new ("[");
  modes = gowl_monitor_get_modes (m);
  for (l = modes; l != NULL; l = l->next)
    {
      GowlOutputMode *om = (GowlOutputMode *)l->data;
      if (l != modes) g_string_append_c (buf, ',');
      g_string_append_printf (buf,
        "{\"width\":%d,\"height\":%d,\"refresh_mhz\":%d}",
        om->width, om->height, om->refresh_mhz);
      gowl_output_mode_free (om);
    }
  g_list_free (modes);
  g_string_append_c (buf, ']');
  cmacs_gowl_unlock ();
  return g_string_free (buf, FALSE);
}

gchar *
cmacs_dispatch_gowl_set_monitor_mode (const gchar *name, gint w, gint h,
                                       gint refresh_mhz, GError **error)
{
  GowlMonitor *m;
  gboolean ok;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  m = dispatch_resolve_monitor (name, error);
  if (m == NULL)
    {
      cmacs_gowl_unlock ();
      return NULL;
    }

  ok = gowl_monitor_set_mode (m, w, h, refresh_mhz);
  cmacs_gowl_unlock ();
  if (!ok)
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Failed to set mode %dx%d@%d on \"%s\"",
                   w, h, refresh_mhz, name);
      return NULL;
    }

  return g_strdup ("t");
}

gchar *
cmacs_dispatch_gowl_monitor_position (const gchar *name, GError **error)
{
  GowlMonitor *m;
  gint x, y;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  m = dispatch_resolve_monitor (name, error);
  if (m == NULL)
    {
      cmacs_gowl_unlock ();
      return NULL;
    }

  gowl_monitor_get_position (m, &x, &y);
  cmacs_gowl_unlock ();
  return g_strdup_printf ("{\"x\":%d,\"y\":%d}", x, y);
}

gchar *
cmacs_dispatch_gowl_set_monitor_pos (const gchar *name, gint x, gint y,
                                      GError **error)
{
  GowlMonitor *m;
  gboolean ok;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  m = dispatch_resolve_monitor (name, error);
  if (m == NULL)
    {
      cmacs_gowl_unlock ();
      return NULL;
    }

  ok = gowl_monitor_set_position (m, x, y);
  cmacs_gowl_unlock ();
  if (!ok)
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Failed to set position (%d,%d) on \"%s\"",
                   x, y, name);
      return NULL;
    }

  return g_strdup ("t");
}

gchar *
cmacs_dispatch_gowl_set_monitor_enabled (const gchar *name, gboolean en,
                                          GError **error)
{
  GowlMonitor *m;
  gboolean ok;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  m = dispatch_resolve_monitor (name, error);
  if (m == NULL)
    {
      cmacs_gowl_unlock ();
      return NULL;
    }

  /* With the layout bookkeeping, not the raw commit: off has to leave
     the layout and hand the output's windows and the selection to a
     lit one, on has to join it again.  The raw gowl_monitor_set_enabled
     alone left windows and focus on a dark screen.  */
  ok = gowl_compositor_set_output_enabled (cmacs_gowl_compositor, m, en);
  cmacs_gowl_unlock ();
  if (!ok)
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Failed to %s monitor \"%s\"",
                   en ? "enable" : "disable", name);
      return NULL;
    }

  return g_strdup ("t");
}

gchar *
cmacs_dispatch_gowl_set_monitor_scale (const gchar *name, gdouble scale,
                                        GError **error)
{
  GowlMonitor *m;
  gboolean ok;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  m = dispatch_resolve_monitor (name, error);
  if (m == NULL)
    {
      cmacs_gowl_unlock ();
      return NULL;
    }

  ok = gowl_monitor_set_scale (m, scale);
  cmacs_gowl_unlock ();
  if (!ok)
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Failed to set scale %.2f on \"%s\" (%g to %g)",
                   scale, name, GOWL_MONITOR_SCALE_MIN,
                   GOWL_MONITOR_SCALE_MAX);
      return NULL;
    }

  return g_strdup ("t");
}

gchar *
cmacs_dispatch_gowl_set_monitor_transform (const gchar *name, gint xform,
                                            GError **error)
{
  GowlMonitor *m;
  gboolean ok;

  GOWL_DISPATCH_CHECK ();

  cmacs_gowl_lock ();
  m = dispatch_resolve_monitor (name, error);
  if (m == NULL)
    {
      cmacs_gowl_unlock ();
      return NULL;
    }

  if (xform < 0 || xform > 7)
    {
      cmacs_gowl_unlock ();
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Invalid transform %d (must be 0-7)", xform);
      return NULL;
    }

  ok = gowl_monitor_set_transform (m, xform);
  cmacs_gowl_unlock ();
  if (!ok)
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "Failed to set transform %d on \"%s\"",
                   xform, name);
      return NULL;
    }

  return g_strdup ("t");
}

/* ---- screensaver (animated libregnum wallpaper) ----------------------- */

/* TRUE iff NAME is a safe screensaver config symbol (kebab-case), so it can be
 * interpolated into an elisp form without injection risk. */
static gboolean
screensaver_config_name_ok (const gchar *name)
{
  gsize i;

  if (name == NULL || name[0] == '\0')
    return FALSE;
  for (i = 0; name[i] != '\0'; i++)
    if (!g_ascii_isalnum (name[i]) && name[i] != '-' && name[i] != '_')
      return FALSE;
  return TRUE;
}

gchar *
cmacs_dispatch_screensaver_set_wallpaper (const gchar *config, GError **error)
{
  g_autofree gchar *expr = NULL;

  GOWL_DISPATCH_CHECK ();

  if (config != NULL && config[0] != '\0')
    {
      if (!screensaver_config_name_ok (config))
        {
          g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                       "invalid screensaver config name: %s", config);
          return NULL;
        }
      expr = g_strdup_printf (
        "(progn (require 'cmacs-screensaver) "
        "(cmacs-screensaver-set-wallpaper '%s) \"t\")", config);
    }
  else
    expr = g_strdup (
      "(progn (require 'cmacs-screensaver) "
      "(cmacs-screensaver-set-wallpaper "
      "(or cmacs-screensaver-wallpaper-config "
      "cmacs-screensaver-default-config)) \"t\")");
  return cmacs_dispatch_eval_string (expr, error);
}

gchar *
cmacs_dispatch_screensaver_stop_wallpaper (GError **error)
{
  GOWL_DISPATCH_CHECK ();
  return cmacs_dispatch_eval_string (
    "(progn (require 'cmacs-screensaver) "
    "(cmacs-screensaver-stop-wallpaper) \"t\")", error);
}

gchar *
cmacs_dispatch_screensaver_list_configs (GError **error)
{
  return cmacs_dispatch_eval_string (
    "(progn (require 'cmacs-screensaver) "
    "(mapconcat (lambda (e) (symbol-name (car e))) "
    "cmacs-screensaver-configs \"\\n\"))", error);
}

gchar *
cmacs_dispatch_screensaver_status (GError **error)
{
  return cmacs_dispatch_eval_string (
    "(progn (require 'cmacs-screensaver) "
    "(prin1-to-string (cmacs-screensaver-status)))", error);
}

gchar *
cmacs_dispatch_screensaver_restart (GError **error)
{
  GOWL_DISPATCH_CHECK ();
  return cmacs_dispatch_eval_string (
    "(progn (require 'cmacs-screensaver) "
    "(cmacs-screensaver-restart) \"t\")", error);
}

gchar *
cmacs_dispatch_screensaver_pause (GError **error)
{
  GOWL_DISPATCH_CHECK ();
  return cmacs_dispatch_eval_string (
    "(progn (require 'cmacs-screensaver) "
    "(cmacs-screensaver-pause) \"t\")", error);
}

gchar *
cmacs_dispatch_screensaver_resume (GError **error)
{
  GOWL_DISPATCH_CHECK ();
  return cmacs_dispatch_eval_string (
    "(progn (require 'cmacs-screensaver) "
    "(cmacs-screensaver-resume) \"t\")", error);
}

gchar *
cmacs_dispatch_screensaver_set_fps (gint fps, GError **error)
{
  g_autofree gchar *expr = NULL;

  GOWL_DISPATCH_CHECK ();
  if (fps < 1 || fps > 240)
    {
      g_set_error (error, CMACS_DISPATCH_ERROR_DOMAIN, 1,
                   "screensaver fps must be 1..240 (got %d)", fps);
      return NULL;
    }
  expr = g_strdup_printf (
    "(progn (require 'cmacs-screensaver) "
    "(cmacs-screensaver-set-fps %d) \"t\")", fps);
  return cmacs_dispatch_eval_string (expr, error);
}

#endif /* HAVE_CMACS_GOWL */

#endif /* HAVE_CMACS_GLIB */
