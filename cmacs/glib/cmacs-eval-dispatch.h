/*
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */

/* cmacs-eval-dispatch.h — shared dispatch for CMacs eval operations
 *
 * Pure C dispatch layer used by both the D-Bus service and the
 * socketpair IPC handler.  All functions run on the Emacs main thread.
 */

#ifndef CMACS_EVAL_DISPATCH_H
#define CMACS_EVAL_DISPATCH_H

#include <config.h>

#ifdef HAVE_CMACS_GLIB

#include "lisp.h"
#include <glib.h>
#include <stdint.h>

/* ── Safe Lisp callback invocation from GLib callbacks ────────────────
 *
 * GLib callbacks fire from `g_main_context_dispatch`, which on the pgtk
 * build is driven by `xg_select` (xgselect.c) -- a code path that does
 * NOT pass through `cmacs_glib_dispatch`, so `waiting_for_input` stays
 * true.  Any Lisp signal raised inside such a callback hits
 * `signal_or_quit`'s impossible branch and aborts the whole process
 * before `safe_funcall`'s internal condition-case can catch it.
 *
 * Use these helpers for every safe_calln from a GLib callback.  They
 * temporarily clear `waiting_for_input` around the call so signals
 * stay inside the condition-case, and stop a `throw' as well, which would
 * otherwise jump over GLib's dispatch loop.  Always-noop when fn is nil.  */
extern void cmacs_dispatch_safe_callN (Lisp_Object fn, ptrdiff_t nargs,
                                       Lisp_Object *args);
extern void cmacs_dispatch_safe_call1 (Lisp_Object fn, Lisp_Object a1);
extern void cmacs_dispatch_safe_call2 (Lisp_Object fn,
                                       Lisp_Object a1, Lisp_Object a2);
extern void cmacs_dispatch_safe_call3 (Lisp_Object fn,
                                       Lisp_Object a1, Lisp_Object a2,
                                       Lisp_Object a3);

/* Like cmacs_dispatch_safe_callN but returns the call's Lisp result
 * (Qnil on nil fn, a signalled error or a throw).  Main thread only. */
extern Lisp_Object cmacs_dispatch_safe_callN_value (Lisp_Object fn,
                                                    ptrdiff_t nargs,
                                                    Lisp_Object *args);

/* True while a Lisp form or function run by any function of this file is
 * on the stack: an RPC, or a GLib callback.  Unlike the variables Lisp
 * tests for that (`inhibit-interaction' and the like), no Lisp can rebind
 * it, so a check that must hold against the form itself asks this.  It
 * does not see work the form left behind to run later -- a timer, a hook,
 * a redefined command.  */
extern bool cmacs_dispatch_in_progress_p (void);

/* Whether the code asking runs for something other than a command of the
 * user's.  THE check for what only a person may do -- unlock the session,
 * approve a paid job, fill a secret: ask this, never a copy of it.
 *
 * First what Lisp cannot fake: a dispatcher on the C stack, a Lisp thread
 * and a timer (which a form that came over an RPC can start, and which
 * outlive it).  Then the variables an agent's or a model's callers bind:
 * `inhibit-interaction', and those of the brigade, the redaction and the
 * journal.  They are a client's own to rebind, so they only ever add a
 * refusal.  Last, whether a command of the user's is what runs: not a
 * hook, a process filter, a function redisplay calls or an event that is a
 * message.  In batch that is not asked.  It does not see a command that
 * was redefined or advised.  Any thread may ask.  */
extern bool cmacs_dispatch_asked_from_aside_p (void);

/* ── One-shot callback registry (cookie-keyed, GC-rooted) ─────────────
 *
 * Async jobs (cmacs-piper subprocess, cmacs-whisper worker, etc.) need
 * to stash a Lisp callback through a C heap struct for the duration of
 * a libgio / pthread round-trip.  Holding a raw Lisp_Object in C heap
 * is wrong: it has no GC root, and Emacs may reclaim the closure
 * mid-job.  Instead, register the callback here -- the registry is a
 * staticpro'd Lisp hash table, so the closure stays rooted -- and pass
 * the integer cookie through C.  On completion, invoke1+pop in one
 * call drops the root atomically. */
extern uint64_t   cmacs_dispatch_callback_register (Lisp_Object fn);

/* Look up + remove + invoke under the input guard.  No-ops cleanly if
 * cookie is unknown (e.g. callback was already invoked). */
extern void cmacs_dispatch_callback_invoke1 (uint64_t cookie, Lisp_Object a1);
extern void cmacs_dispatch_callback_invokeN (uint64_t cookie,
                                             ptrdiff_t nargs,
                                             Lisp_Object *args);

/* Drop without invoking (cancellation path). */
extern void cmacs_dispatch_callback_drop    (uint64_t cookie);

/* Quote S for splicing inside a Lisp string literal: `"' and `\' get a
   backslash, everything else (newlines, UTF-8) passes through verbatim.
   Use this, never g_strescape, whose octal escapes the Lisp reader turns
   into raw bytes.  NULL is treated as "".  Caller g_frees. */
gchar *cmacs_dispatch_lisp_escape (const gchar *s);

/* Quote S for splicing inside a JSON string literal.  NULL is treated
   as "".  Caller g_frees. */
gchar *cmacs_dispatch_json_escape (const gchar *s);

/* STR (a Lisp string) as a freshly allocated, always-valid UTF-8 C
   string: multibyte text is encoded, and any byte sequence that is not
   UTF-8 afterwards -- raw bytes from a binary buffer, a unibyte string's
   high bytes -- becomes U+FFFD.  Every string that leaves the editor
   over D-Bus, JSON or MCP must pass through this: GVariant and the JSON
   parsers reject invalid UTF-8 outright, and the reply then never
   arrives.  A non-string yields "".  Caller g_frees. */
gchar *cmacs_dispatch_string_to_utf8 (Lisp_Object str);

/* Evaluate EXPRESSION as elisp.  On success, return the printed
   result (caller must g_free).  On error -- including a reader error
   in EXPRESSION itself -- set *ERROR and return NULL. */
gchar *cmacs_dispatch_eval (const gchar *expression, GError **error);

/* Evaluate EXPRESSION as elisp.  Like cmacs_dispatch_eval, but when the
   result is a string it is returned verbatim (not prin1-quoted); other
   value types still fall back to the printed representation.  Intended
   for tools that surface raw text such as file contents.  Caller must
   g_free.  On error, set *ERROR and return NULL. */
gchar *cmacs_dispatch_eval_string (const gchar *expression,
                                   GError **error);

/* Parse the org-mode buffer BUFFER into a JSON document: buffer-level
   keywords (#+TITLE etc.) plus a nested headline tree (title, level,
   todo, priority, tags, scheduled/deadline/closed, property drawer,
   body text, children).  MATCH is an org agenda match string
   ("work+urgent/TODO" syntax) filtering entries, or NULL/"" for all.
   MAX_DEPTH > 0 limits headline depth.  Returns the JSON string
   (caller g_frees), or NULL with *ERROR set.  Shared by the D-Bus
   Edit.GetOrgContent method and the MCP get_org_content tool so the
   two surfaces stay identical. */
gchar *cmacs_dispatch_org_content (const gchar *buffer,
                                   const gchar *match,
                                   gint         max_depth,
                                   gboolean     include_body,
                                   gboolean     include_properties,
                                   GError     **error);

/* Insert TEXT into the org-mode buffer BUFFER, org-aware.  HEADING
   targets a headline by exact title or by a slash-separated outline
   path ("Projects/cmacs/Log"); empty inserts relative to the whole
   buffer.  CREATE makes missing path components.  POSITION is one of
   "top" (after the entry's meta data), "bottom" (end of the entry's
   own body, before the first child; the default), "subtree-end", or
   "point".  WRAP names an org block ("src" with LANG, "quote",
   "example", "verse", "center", or any custom #+begin_ name); DRAWER
   wraps in a :DRAWER: drawer; CHILD creates a new child headline
   (with optional TODO keyword and colon-separated TAGS) whose body
   is the text; TIMESTAMP prepends an inactive org timestamp.
   Returns a status string (caller g_frees) or NULL with *ERROR.
   Shared by D-Bus Edit.InsertOrg and the MCP insert_org tool. */
gchar *cmacs_dispatch_org_insert (const gchar *buffer,
                                  const gchar *text,
                                  const gchar *heading,
                                  const gchar *position,
                                  const gchar *wrap,
                                  const gchar *lang,
                                  const gchar *drawer,
                                  const gchar *child,
                                  const gchar *todo,
                                  const gchar *tags,
                                  gboolean     create,
                                  gboolean     timestamp,
                                  GError     **error);

/* Open PATH in Emacs via find-file. */
void cmacs_dispatch_find_file (const gchar *path);

/* Display TEXT in the echo area via message. */
void cmacs_dispatch_message (const gchar *text);

/* Require GI namespace NS version VER.  Returns TRUE on success. */
gboolean cmacs_dispatch_gi_require (const gchar *ns, const gchar *ver,
                                    GError **error);

/* Call GI function FUNC in namespace NS with string args.
   Returns printed result (caller must g_free), or NULL on error. */
gchar *cmacs_dispatch_gi_call (const gchar *ns, const gchar *func,
                               const gchar *const *args, gint n_args,
                               GError **error);

/* List functions in GI namespace NS.
   Returns NULL-terminated string array (caller must g_strfreev). */
gchar **cmacs_dispatch_gi_list_functions (const gchar *ns);

/* ── Gowl compositor dispatch (bypasses elisp for performance) ───── */

#ifdef HAVE_CMACS_GOWL

#include <gowl.h>
/* Not reachable through <gowl.h>, which follows the GowlInputCapture
 * precedent of leaving the input machinery out of the umbrella. */
#include <core/gowl-input-recorder.h>

/* Global compositor instance, defined in cmacs-gowl.c. */
extern GowlCompositor *cmacs_gowl_compositor;

/* List clients as JSON array string. */
gchar *cmacs_dispatch_gowl_list_clients (GError **error);

/* Get focused client info as JSON string. */
gchar *cmacs_dispatch_gowl_focused_client (GError **error);

/* Spawn a command. */
gchar *cmacs_dispatch_gowl_spawn (const gchar *command, GError **error);

/* List monitors as JSON array string. */
gchar *cmacs_dispatch_gowl_list_monitors (GError **error);

/* Add a keybind.  DESC is an optional human-readable description of
   what the bind does; it never affects dispatch and may be NULL.
   Returns "t" on success. */
gchar *cmacs_dispatch_gowl_add_keybind (const gchar *key, gint action,
                                         const gchar *arg,
                                         const gchar *desc,
                                         GError **error);

/* Run the action bound to KEY, as if the key had been pressed.
   Returns "t" if a bind matched, "nil" otherwise.  Not the same as
   injecting the key: injection goes to the focused client and never
   consults the keybind table. */
gchar *cmacs_dispatch_gowl_run_keybind (const gchar *key, GError **error);

/* List keybinds as JSON array string. */
gchar *cmacs_dispatch_gowl_list_keybinds (GError **error);

/* Run gowl macro NAME with ARGS (NULL-terminated, may be NULL) through
   the macro module, loading it on first use.  Returns the module's
   reply line, "OK ..." or "ERROR ...". */
gchar *cmacs_dispatch_gowl_run_macro (const gchar *name,
                                      const gchar * const *args,
                                      GError **error);

/* Input broadcasting: VERB is status, list, on, off, toggle or panic.
   Through Elisp (`cmacs-gowl-broadcast-rpc'), which loads the opt-in
   module when needed.  Returns the module's reply text or "ERROR ...". */
gchar *cmacs_dispatch_gowl_broadcast (const gchar *verb, GError **error);

/* The floating desktop: VERB is one of the floatdesk module's command
   words without the `floatdesk-' prefix, ARGS (nullable) its arguments
   on one line.  Through Elisp (`cmacs-gowl-floatdesk-rpc'), which loads
   the module if needed.  Returns the module's reply or "ERROR ...". */
gchar *cmacs_dispatch_gowl_floatdesk (const gchar *verb, const gchar *args,
                                      GError **error);

/* Hotkeys (AutoHotkey for gowl): VERB is one of the hotkey module's
   command words without the `hotkey-' prefix, ARGS (nullable) its
   arguments on one line.  Through Elisp (`cmacs-gowl-hotkey-rpc'),
   which loads the module if needed.  Returns the module's reply or
   "ERROR ...". */
gchar *cmacs_dispatch_gowl_hotkey (const gchar *verb, const gchar *args,
                                   GError **error);

/* Add a window rule. */
gchar *cmacs_dispatch_gowl_add_rule (const gchar *app_id,
                                      const gchar *title,
                                      guint32 tags, gboolean floating,
                                      gint monitor, GError **error);

/* Set layout, mfact, nmaster, view tags. */
gchar *cmacs_dispatch_gowl_set_mfact (gdouble mfact, GError **error);
gchar *cmacs_dispatch_gowl_set_nmaster (gint n, GError **error);
gchar *cmacs_dispatch_gowl_view_tags (guint32 tagmask, GError **error);

/* Session control. */
gchar *cmacs_dispatch_gowl_lock (GError **error);
gchar *cmacs_dispatch_gowl_unlock (GError **error);
gchar *cmacs_dispatch_gowl_reload_config (GError **error);

/* Animated libregnum screensaver wallpaper.  CONFIG is a config name from
 * `cmacs-screensaver-configs' (NULL/"" = the configured/default one). */
gchar *cmacs_dispatch_screensaver_set_wallpaper (const gchar *config,
                                                 GError **error);
gchar *cmacs_dispatch_screensaver_stop_wallpaper (GError **error);
gchar *cmacs_dispatch_screensaver_list_configs (GError **error);
gchar *cmacs_dispatch_screensaver_status (GError **error);
gchar *cmacs_dispatch_screensaver_restart (GError **error);
gchar *cmacs_dispatch_screensaver_pause (GError **error);
gchar *cmacs_dispatch_screensaver_resume (GError **error);
gchar *cmacs_dispatch_screensaver_set_fps (gint fps, GError **error);

/* Input recording.  All four return the recorder's JSON payload, or
 * NULL with ERROR set.  Recording is gated by the compositor's own
 * `input-recording' config key -- deliberately NOT by whatever allows
 * the send_keys / input-injection path, since capturing what somebody
 * types is a different permission from typing for them.  See
 * deps/gowl/docs/input-recording.org. */
gchar *cmacs_dispatch_gowl_start_recording (guint max_seconds,
                                             guint max_events,
                                             GError **error);
gchar *cmacs_dispatch_gowl_drain_recording (const gchar *token,
                                             GError **error);
gchar *cmacs_dispatch_gowl_stop_recording (const gchar *token,
                                            GError **error);
gchar *cmacs_dispatch_gowl_recording_status (GError **error);

/* Get config property by name. */
gchar *cmacs_dispatch_gowl_config_get (const gchar *property,
                                        GError **error);

/* Find client by app-id or title pattern. */
gchar *cmacs_dispatch_gowl_find_client (const gchar *pattern,
                                         const gchar *by, GError **error);

/* Monitor info by name (JSON string). */
gchar *cmacs_dispatch_gowl_monitor_info (const gchar *name,
                                          GError **error);

/* Monitor modes by name (JSON array string). */
gchar *cmacs_dispatch_gowl_monitor_modes (const gchar *name,
                                           GError **error);

/* Set monitor mode. */
gchar *cmacs_dispatch_gowl_set_monitor_mode (const gchar *name,
                                              gint w, gint h,
                                              gint refresh_mhz,
                                              GError **error);

/* Monitor position by name (JSON string). */
gchar *cmacs_dispatch_gowl_monitor_position (const gchar *name,
                                              GError **error);

/* Set monitor position. */
gchar *cmacs_dispatch_gowl_set_monitor_pos (const gchar *name,
                                             gint x, gint y,
                                             GError **error);

/* Enable/disable monitor. */
gchar *cmacs_dispatch_gowl_set_monitor_enabled (const gchar *name,
                                                 gboolean en,
                                                 GError **error);

/* Set monitor scale. */
gchar *cmacs_dispatch_gowl_set_monitor_scale (const gchar *name,
                                               gdouble scale,
                                               GError **error);

/* Set monitor transform. */
gchar *cmacs_dispatch_gowl_set_monitor_transform (const gchar *name,
                                                    gint xform,
                                                    GError **error);

#endif /* HAVE_CMACS_GOWL */

#endif /* HAVE_CMACS_GLIB */
#endif /* CMACS_EVAL_DISPATCH_H */
