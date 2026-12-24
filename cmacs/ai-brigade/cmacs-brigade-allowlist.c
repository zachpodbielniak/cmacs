/* cmacs-brigade-allowlist.c --- the tool authorisation gate.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Decides whether an agent may call a tool.  Three properties matter and
 * each of them is why this is C rather than Elisp:
 *
 *   1. It is not rewritable by its subject.  An allowlist implemented in
 *      Lisp is only as strong as the weakest tool: any agent that can
 *      reach `eval' can redefine the function that decides what it is
 *      allowed to do.  This one cannot be reached from Lisp at all
 *      except through a read-only predicate.
 *
 *   2. It is reachable from the relay.  `emacs --mcp-relay' filters a
 *      CLI agent's tool set before any Lisp VM exists in that process,
 *      so the decision has to be a plain C function over a string.
 *
 *   3. It fails closed.  An unparseable or empty allowlist grants
 *      nothing.  The privileged set below is withheld from "*" only when
 *      `cmacs-brigade-restrict-privileged-tools' is set; by default the
 *      wildcard grants everything an agent could call.
 *
 * The decision takes an explicit CmacsBrigadePolicy rather than reading
 * Lisp variables inline, because one of its two callers has no Lisp VM
 * (see cmacs_brigade_policy_from_env).
 *
 * The gate is a filter, not just a check: an in-process agent is handed
 * an executor containing only the tools it passed, so an unauthorised
 * call is not merely refused, it is unrepresentable.  The predicate is
 * defence in depth for the paths where filtering is not possible. */

#include <config.h>

#ifdef HAVE_CMACS_AI_BRIGADE

#include "lisp.h"
#include "cmacs-brigade.h"

#include <glib.h>
#include <string.h>

/* Tools that hand an agent the whole machine.  Naming one of these in an
 * allowlist works; matching one via "*" or a group does not.  The point
 * is that granting a capability has to be a deliberate act, not a side
 * effect of granting something broad.
 *
 * `eval' and `bash'/`shell' are obvious.  The C-patching tools are here
 * because cmacs can rewrite its own running code: an agent with
 * cmacs_c_patch_defun can replace this very function.  `write'/`edit'
 * are not privileged -- writing files is ordinary agent work, and that
 * is what isolation backends are for. */
static const gchar *const cmacs_brigade__privileged[] = {
  "eval",
  "bash",
  "shell",
  "execute_command",
  "send_keys",
  /* The same power by other doors: text into a subprocess (a shell is
   * a subprocess), any introspected C function, and keys typed into
   * the focused window by the hotkey module's Send.  A file of
   * podomation DSL is `podomation_eval_dsl' with one more step.  */
  "send_to_process",
  "gi_call",
  "gowl_hotkey_send",
  "podomation_load_file",
  /* Spelled with underscores; the MCP names are dotted
   * ("cmacs.c.patch_defun") and cmacs_brigade_tool_privileged compares
   * them with the dots folded.  */
  "cmacs_c_patch_defun",
  "cmacs_c_unpatch_defun",
  "cmacs_c_unpatch_all",
  "cmacs_c_compile_snippet",
  "cmacs_c_call_handle",
  "crispy_eval",
  "bacon_eval",
  "podomation_eval_dsl",
  "podomation_repl_eval",
  /* Recording what the user really types is a different permission
   * from typing for them; gowl gates it behind its own config key too,
   * but an agent should have to be named for it, not swept in by "*". */
  "gowl_start_recording",
  "gowl_drain_recording",
  "gowl_stop_recording",
  /* The macro recorder watches the same input; a macro runs arbitrary
   * code in the compositor (it can type, like send_keys), and so does
   * the macro a sentence names; the clipboard history is everything the
   * person copied, passwords included. */
  "gowl_macro_record",
  "gowl_macro_run",
  "gowl_macro_voice_match",
  "gowl_clipboard_list",
  "gowl_clipboard_entry",
  "gowl_clipboard_copy",
  /* The hotkey module's history is the last 64 keys it saw -- the
   * real keyboard, passwords included, and loading the module to answer
   * starts the logging.  Adding a hotkey binds a real key to {send:} or
   * {shell:} actions that outlive the call: `gowl_hotkey_send' and
   * `shell' with a delay.  `gowl_hotkey_fire' stays out: it runs a
   * hotkey someone already defined, and defining one is privileged. */
  "gowl_hotkey_history",
  "gowl_hotkey_add",
  /* JavaScript in the user's logged-in browser sessions. */
  "gsurf_eval_js",
  /* `shell' by another name: each starts a program of the caller's
   * choosing -- in the session, on a window that is on no screen, or on
   * the agent's own desktop.  All three run as the user. */
  "gowl_spawn",
  "stage_spawn",
  "desktop_launch",
  /* LQL has an `exec' source, so a query is a command line.  A watch is
   * a query on a timer that outlives the call, and a chart runs the
   * query it draws. */
  "lql_query",
  "lql_watch",
  "lql_chart",
  /* A `.ccad' part is C compiled and run inside the editor by crispy:
   * `crispy_eval' with a file in between.  Writing a part evaluates it.
   * The tools that only read an evaluated part stay out. */
  "cad_eval",
  "cad_set_source",
  "cad_patch_source",
  /* A schedule entry names its own agent and tools and fires after this
   * caller is gone. */
  "schedule_create",
  /* An event starts whatever pod listens for it, with arguments the
   * caller chose; the shell module's pods are the ordinary case. */
  "podomation_emit_event",
  NULL
};

/* Prefixes an agent may never call regardless of allowlist.
 *
 * brigade_ would let an agent spawn agents outside the orchestrator's
 * accounting and budget; ai_ is the same recursion guard cmacs-ai's MCP
 * bridge already applies (cmacs/ai/cmacs-ai-mcp-bridge.c), kept here so
 * the two paths cannot drift. */
static const gchar *const cmacs_brigade__blocked_prefixes[] = {
  "ai_",
  "brigade_",
  NULL
};

gboolean
cmacs_brigade_tool_privileged (const gchar *tool_name)
{
  gsize i;

  if (tool_name == NULL) return TRUE;   /* fail closed */
  for (i = 0; cmacs_brigade__privileged[i] != NULL; i++)
    {
      const gchar *a = tool_name;
      const gchar *b = cmacs_brigade__privileged[i];

      /* `.' and `_' are the same character here.  The C-patching tools
       * are published as "cmacs.c.patch_defun" and listed above as
       * "cmacs_c_patch_defun"; an exact comparison never matched, so a
       * "*" grant reached every one of them.  Some MCP clients also
       * rewrite the dots before sending the name back, and both
       * spellings have to land on the same entry.  */
      while (*a != '\0' && *b != '\0'
             && ((*a == '.' ? '_' : *a) == (*b == '.' ? '_' : *b)))
        {
          a++;
          b++;
        }
      if (*a == '\0' && *b == '\0')
        return TRUE;
    }
  return FALSE;
}

static gboolean
blocked_outright (const gchar *tool_name)
{
  gsize i;

  for (i = 0; cmacs_brigade__blocked_prefixes[i] != NULL; i++)
    if (g_str_has_prefix (tool_name, cmacs_brigade__blocked_prefixes[i]))
      return TRUE;
  return FALSE;
}

/* ── Policy ──────────────────────────────────────────────────────────
 *
 * The two knobs that shape a decision live in Lisp variables inside the
 * editor.  The relay has no Lisp VM: it runs before syms_of_* and reads
 * the same globals as all-zero, which happens to be nil.  For a long
 * time that meant the relay quietly disagreed with the editor -- the
 * recursion block (default t) was off there, and a user who set
 * `cmacs-brigade-restrict-privileged-tools' was not honoured for CLI
 * agents at all.  So the policy is an explicit value: the editor reads
 * it from its variables, the relay from environment the editor wrote
 * next to the allowlist, and neither ever touches a Lisp global it
 * cannot be sure exists.  */

void
cmacs_brigade_policy_from_lisp (CmacsBrigadePolicy *out)
{
  out->restrict_privileged = !NILP (Vcmacs_brigade_restrict_privileged_tools);
  out->block_recursive     = !NILP (Vcmacs_brigade_block_recursive_tools);
}

/* "1"/"true"/"t"/"yes" mean set; anything else (including unset) means
 * DEF.  Mirrors the defaults of the two DEFVARs below so a relay started
 * by an older config file behaves like the editor's defaults. */
static gboolean
env_flag (const gchar *name, gboolean def)
{
  const gchar *v = g_getenv (name);

  if (v == NULL || v[0] == '\0') return def;
  return g_strcmp0 (v, "1") == 0 || g_ascii_strcasecmp (v, "true") == 0
         || g_ascii_strcasecmp (v, "t") == 0
         || g_ascii_strcasecmp (v, "yes") == 0;
}

void
cmacs_brigade_policy_from_env (CmacsBrigadePolicy *out)
{
  out->restrict_privileged
    = env_flag (CMACS_BRIGADE_ENV_RESTRICT_PRIVILEGED, FALSE);
  out->block_recursive
    = env_flag (CMACS_BRIGADE_ENV_BLOCK_RECURSIVE, TRUE);
}

gboolean
cmacs_brigade_tool_allowed (const gchar *allowlist, const gchar *tool_name)
{
  CmacsBrigadePolicy policy;

  cmacs_brigade_policy_from_lisp (&policy);
  return cmacs_brigade_tool_allowed_with_policy (allowlist, tool_name,
                                                 &policy);
}

gboolean
cmacs_brigade_tool_allowed_with_policy (const gchar *allowlist,
                                        const gchar *tool_name,
                                        const CmacsBrigadePolicy *policy)
{
  g_auto (GStrv) entries = NULL;
  g_autofree gchar *group = NULL;
  gboolean privileged, saw_wildcard = FALSE;
  gsize i;

  /* Fail closed on anything malformed or empty. */
  if (tool_name == NULL || tool_name[0] == '\0') return FALSE;
  if (allowlist == NULL || allowlist[0] == '\0') return FALSE;
  if (policy == NULL) return FALSE;
  if (policy->block_recursive && blocked_outright (tool_name))
    return FALSE;

  /* Off by default: "*" hands over everything, the privileged set
   * included.  Setting `cmacs-brigade-restrict-privileged-tools' puts
   * those back behind naming each one outright. */
  privileged = policy->restrict_privileged
               && cmacs_brigade_tool_privileged (tool_name);

  /* Resolve the tool's group once, so a group grant can be matched
   * without holding the registry lock inside the scan loop.  (The relay
   * has an empty registry; groups were expanded before it started.) */
  {
    CmacsBrigadeTool *t = cmacs_brigade_registry_lookup (tool_name);
    if (t != NULL)
      {
        group = g_strdup (t->group);
        cmacs_brigade_tool_destroy (t);
      }
  }

  entries = g_strsplit (allowlist, ",", -1);
  for (i = 0; entries[i] != NULL; i++)
    {
      const gchar *e = g_strstrip (entries[i]);

      if (e[0] == '\0') continue;

      /* Exact name always wins, including for the privileged set --
       * that is the deliberate act the set exists to require. */
      if (strcmp (e, tool_name) == 0) return TRUE;

      if (strcmp (e, "*") == 0)
        {
          saw_wildcard = TRUE;
          continue;
        }

      /* Group grant.  Never unlocks a privileged tool: a group is a
       * convenience, and convenience must not be able to hand over
       * `eval' because some future tool was filed under the same
       * heading. */
      if (group != NULL && !privileged && strcmp (e, group) == 0)
        return TRUE;
    }

  return saw_wildcard && !privileged;
}

/* ── Expansion ────────────────────────────────────────────────────
 *
 * The relay runs in its own process and has no registry: it is spawned
 * by the AI CLI, not by cmacs, so nothing has ever called
 * `cmacs-brigade-deftool' there.  A group name therefore cannot be
 * resolved on that side, and an allowlist of "weather" would match
 * nothing at all -- silently, which is the worst way to fail.
 *
 * So groups are expanded here, in the process that owns the registry,
 * at the moment the agent's .mcp.json is written.  What reaches the
 * relay in CMACS_BRIGADE_ALLOW is always a concrete list of tool names,
 * and the relay only ever does exact matching plus the blocked-prefix
 * and privileged rules, which need no registry. */

struct expand_ctx
{
  const gchar *group;   /* the group being expanded */
  GString     *out;
  gboolean    *any;     /* set when the group matched something */
};

static void
expand_group (const CmacsBrigadeTool *tool, gpointer user_data)
{
  struct expand_ctx *ctx = user_data;

  if (tool->group == NULL || strcmp (tool->group, ctx->group) != 0) return;
  /* A group must not smuggle in a privileged tool -- same rule the
   * matcher applies, restated here because expansion bypasses it. */
  if (!NILP (Vcmacs_brigade_restrict_privileged_tools)
      && cmacs_brigade_tool_privileged (tool->name))
    return;
  if (ctx->out->len > 0) g_string_append_c (ctx->out, ',');
  g_string_append (ctx->out, tool->name);
  *ctx->any = TRUE;
}

/* Resolve ALLOWLIST into a form the relay can evaluate without a
 * registry.  Returns a newly allocated string; free with g_free.
 *
 * Each entry is treated as follows:
 *
 *   "*"                 kept verbatim -- it means "every ordinary
 *                       tool", including cmacs's own built-in MCP
 *                       tools, which this registry has never heard of
 *   a known group name   expanded to the brigade tools in that group
 *   anything else        kept verbatim
 *
 * That last case is the important one.  The registry holds only tools
 * registered through `cmacs-brigade-deftool'; the bulk of what an agent
 * uses (project_read_file, memory_search, gowl_*, ...) is registered
 * directly on the MCP server in C and is invisible here.  Dropping
 * unrecognised names would therefore quietly strip an agent of almost
 * everything it was granted, so an unknown entry passes through and the
 * relay matches it by name against what the server actually offers. */
gchar *
cmacs_brigade_allowlist_expand (const gchar *allowlist)
{
  GString *out = g_string_new (NULL);
  g_auto (GStrv) entries = NULL;
  gsize i;

  if (allowlist == NULL || allowlist[0] == '\0')
    return g_string_free (out, FALSE);

  entries = g_strsplit (allowlist, ",", -1);
  for (i = 0; entries[i] != NULL; i++)
    {
      const gchar *e = g_strstrip (entries[i]);
      gboolean matched = FALSE;
      struct expand_ctx ctx;

      if (e[0] == '\0') continue;

      ctx.group = e;
      ctx.out   = out;
      ctx.any   = &matched;
      cmacs_brigade_registry_foreach (expand_group, &ctx);

      if (matched) continue;             /* it was a group */

      if (out->len > 0) g_string_append_c (out, ',');
      g_string_append (out, e);
    }

  return g_string_free (out, FALSE);
}

/* ── DEFUN ────────────────────────────────────────────────────────── */

DEFUN ("cmacs-brigade-tool-allowed-p", Fcmacs_brigade_tool_allowed_p,
       Scmacs_brigade_tool_allowed_p, 2, 2, 0,
       doc: /* Return t if ALLOWLIST authorises calling TOOL-NAME.

ALLOWLIST is a comma-separated string of tool names and/or group names.
The literal "*" grants every ordinary tool.  Whether it also grants the
privileged set \(`eval', `bash', the C-patching tools and friends) is
decided by `cmacs-brigade-restrict-privileged-tools': nil, the default,
lets "*" cover them; t puts them back behind being named outright.  A
group grant never reaches a privileged tool.  While
`cmacs-brigade-block-recursive-tools' is non-nil (the default), tools
whose names begin with "ai_" or "brigade_" are refused unconditionally,
so an agent cannot spawn agents outside the orchestrator's budget
accounting.

The same two settings are exported to a CLI agent's relay as
CMACS_BRIGADE_RESTRICT_PRIVILEGED and CMACS_BRIGADE_BLOCK_RECURSIVE when
its config is written, so the relay's answer matches this one.

This is a read-only view of the C gate, exposed so configurations and
tests can ask what an agent would be permitted.  Answering nil here does
not merely predict a refusal: in-process agents are handed an executor
built from the tools that passed this test, so a refused tool is absent
rather than rejected.  */)
  (Lisp_Object allowlist, Lisp_Object tool_name)
{
  CHECK_STRING (tool_name);
  if (NILP (allowlist)) return Qnil;
  CHECK_STRING (allowlist);
  return cmacs_brigade_tool_allowed (SSDATA (allowlist), SSDATA (tool_name))
    ? Qt : Qnil;
}

DEFUN ("cmacs-brigade-allowlist-expand", Fcmacs_brigade_allowlist_expand,
       Scmacs_brigade_allowlist_expand, 1, 1, 0,
       doc: /* Resolve group names in ALLOWLIST to concrete tool names.

Returns a comma-separated string suitable for CMACS_BRIGADE_ALLOW in a
spawned agent's environment.  Group names expand to the brigade tools in
that group; "*" and any name the registry does not recognise pass
through untouched, the latter because most of what an agent uses is a
built-in MCP tool this registry has never seen.

Expansion happens here rather than in the relay because the relay runs
in its own process with an empty registry -- a group name would resolve
to nothing there, and would do so silently.  */)
  (Lisp_Object allowlist)
{
  g_autofree gchar *expanded = NULL;

  if (NILP (allowlist)) return build_string ("");
  CHECK_STRING (allowlist);
  expanded = cmacs_brigade_allowlist_expand (SSDATA (allowlist));
  return build_string (expanded ? expanded : "");
}

DEFUN ("cmacs-brigade-tool-privileged-p", Fcmacs_brigade_tool_privileged_p,
       Scmacs_brigade_tool_privileged_p, 1, 1, 0,
       doc: /* Return t if TOOL-NAME is in the privileged set.

A group grant never reaches a privileged tool, and neither does "*"
while `cmacs-brigade-restrict-privileged-tools' is non-nil; naming the
tool outright always does.  */)
  (Lisp_Object tool_name)
{
  CHECK_STRING (tool_name);
  return cmacs_brigade_tool_privileged (SSDATA (tool_name)) ? Qt : Qnil;
}

void syms_of_cmacs_ai_brigade_allowlist (void);
void
syms_of_cmacs_ai_brigade_allowlist (void)
{
  DEFVAR_LISP ("cmacs-brigade-restrict-privileged-tools",
               Vcmacs_brigade_restrict_privileged_tools,
               doc: /* Whether `*' withholds the privileged tools.

nil, the default, means `*' grants everything an agent could call --
eval, shell, bash, execute_command, send_keys, crispy_eval, bacon_eval
and the C-patching tools included.

Set it to t to put those back behind a deliberate naming, so an agent
granted `*' cannot reach them and a definition has to list each one it
wants:

  (setq cmacs-brigade-restrict-privileged-tools t)

Which tools an agent is offered at all is still its own allowlist; this
only decides whether the wildcard covers the dangerous end of it.  */);
  Vcmacs_brigade_restrict_privileged_tools = Qnil;

  DEFVAR_LISP ("cmacs-brigade-block-recursive-tools",
               Vcmacs_brigade_block_recursive_tools,
               doc: /* Whether tools named `ai_*' or `brigade_*' are refused.

t by default, and a different thing from the privileged set.  Those names
reach back into the orchestrator: an agent that can call them starts work
outside its own budget accounting, and through `ai_call' can recurse into
itself without bound.  The `agent_*' tools are the sanctioned way to hand
work to another agent and are unaffected by this.

Set to nil to lift it.  */);
  Vcmacs_brigade_block_recursive_tools = Qt;

  defsubr (&Scmacs_brigade_tool_allowed_p);
  defsubr (&Scmacs_brigade_allowlist_expand);
  defsubr (&Scmacs_brigade_tool_privileged_p);
}

#endif /* HAVE_CMACS_AI_BRIGADE */
