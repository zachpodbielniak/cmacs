/* cmacs-ai-client.c --- AiClient handle registry + lifecycle DEFUNs.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Provider clients (AiClaudeClient, AiOpenAIClient, ...) are opaque
 * GObjects.  Rather than wrap each in a new Lisp type, we expose them
 * via integer handles keyed into a GHashTable that holds the only ref
 * to each instance.  Elisp code creates a handle with
 * (cmacs-ai-client-new 'claude), passes it to higher-level DEFUNs,
 * and frees it explicitly or via kill-buffer-hook.
 *
 * The handle space is monotonic guint64 to avoid ABA on reuse.  We
 * deliberately do NOT hold Lisp_Objects on the C side: there is no
 * GC root for them, and Emacs may reclaim closures stored in C heap
 * mid-async-call. */

#include <config.h>

#ifdef HAVE_CMACS_AI

#include "lisp.h"
#include "coding.h"   /* ENCODE_FILE for the MCP config path */
#include "cmacs-ai.h"

#include <ai-glib.h>
#include <glib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <glib/gstdio.h>

/* ── Registry ───────────────────────────────────────────────────── */

static GHashTable *cmacs_ai__clients = NULL;   /* guint -> GObject */
static guint       cmacs_ai__next_handle = 1;
static GMutex      cmacs_ai__client_mutex;

void
cmacs_ai_client_registry_init (void)
{
  static gboolean done = FALSE;
  if (done) return;
  done = TRUE;
  g_mutex_init (&cmacs_ai__client_mutex);
  cmacs_ai__clients = g_hash_table_new_full (g_direct_hash, g_direct_equal,
                                             NULL, g_object_unref);
}

guint
cmacs_ai_client_register (gpointer client_gobject)
{
  g_return_val_if_fail (G_IS_OBJECT (client_gobject), 0);
  g_mutex_lock (&cmacs_ai__client_mutex);
  guint h = cmacs_ai__next_handle++;
  /* Take a ref so the registry holds the only strong ref. */
  g_hash_table_insert (cmacs_ai__clients,
                       GUINT_TO_POINTER (h),
                       g_object_ref (client_gobject));
  g_mutex_unlock (&cmacs_ai__client_mutex);
  return h;
}

gpointer
cmacs_ai_client_lookup (guint handle)
{
  g_mutex_lock (&cmacs_ai__client_mutex);
  gpointer p = g_hash_table_lookup (cmacs_ai__clients,
                                    GUINT_TO_POINTER (handle));
  g_mutex_unlock (&cmacs_ai__client_mutex);
  return p;
}

void
cmacs_ai_client_unregister (guint handle)
{
  g_mutex_lock (&cmacs_ai__client_mutex);
  g_hash_table_remove (cmacs_ai__clients, GUINT_TO_POINTER (handle));
  g_mutex_unlock (&cmacs_ai__client_mutex);
}

/* ── Provider construction ──────────────────────────────────────── */

/* The string value of KEY in the endpoint plist EP, or NULL.  Only
 * strings are honoured: a number or a symbol in a URL slot is a config
 * mistake worth ignoring rather than coercing into something plausible. */
static const gchar *
cmacs_ai__endpoint_string (Lisp_Object ep, const char *key)
{
  Lisp_Object v = plist_get (ep, intern (key));
  return STRINGP (v) ? SSDATA (v) : NULL;
}

/* Build an OpenAI-compatible client from one `cmacs-ai-openai-compatible-endpoints'
 * entry.
 *
 * :api-key-env names an environment variable rather than holding the
 * secret, which is what keeps a token out of a customize file that
 * often lives in a git repository.  An explicit :api-key still wins, and
 * an empty string is meaningful to ai-glib -- it disables the
 * Authorization header for a local server that wants none, which is a
 * different thing from "unset, go look elsewhere". */
static void
cmacs_ai__apply_endpoint (Lisp_Object ep, gpointer c)
{
  const gchar *base_url = cmacs_ai__endpoint_string (ep, ":base-url");
  const gchar *api_key  = cmacs_ai__endpoint_string (ep, ":api-key");
  const gchar *key_env  = cmacs_ai__endpoint_string (ep, ":api-key-env");
  const gchar *model    = cmacs_ai__endpoint_string (ep, ":model");
  const gchar *image    = cmacs_ai__endpoint_string (ep, ":image-model");
  const gchar *embed    = cmacs_ai__endpoint_string (ep, ":embedding-model");

  if (base_url != NULL)
    g_object_set (c, "base-url", base_url, NULL);
  if (api_key == NULL && key_env != NULL)
    api_key = g_getenv (key_env);
  if (api_key != NULL)
    g_object_set (c, "api-key", api_key, NULL);
  if (model != NULL)
    g_object_set (c, "model", model, NULL);
  if (image != NULL)
    g_object_set (c, "image-model", image, NULL);
  if (embed != NULL)
    g_object_set (c, "embedding-model", embed, NULL);
}

static AiOpenAICompatibleClient *
cmacs_ai__openai_compatible_from_endpoint (Lisp_Object ep)
{
  /* A config of its own, on purpose: the shared one holds the key and
   * URL of `openai-compatible' itself, and an entry that names no key must
   * not send that one to another server. */
  AiOpenAICompatibleClient *c = ai_openai_compatible_client_new ();
  cmacs_ai__apply_endpoint (ep, c);
  return c;
}

/* ── ACP agents (`cmacs-ai-acp-agents') ─────────────────────────────
 *
 * The value of KEY in PLIST through *VALUE, and whether KEY is there at
 * all.  Presence matters separately from value: `:client-fs nil' turns
 * a default-on capability off, which `plist_get' cannot tell from the
 * key being absent.  Walks by hand so a malformed plist ends the search
 * instead of signalling -- this runs inside provider construction,
 * where an error would leak the half-built client. */
static bool
cmacs_ai__plist_has (Lisp_Object plist, const char *key, Lisp_Object *value)
{
  Lisp_Object k = intern (key), tail;

  for (tail = plist; CONSP (tail) && CONSP (XCDR (tail));
       tail = XCDR (XCDR (tail)))
    if (EQ (XCAR (tail), k))
      {
        *value = XCAR (XCDR (tail));
        return true;
      }
  return false;
}

/* Push one `cmacs-ai-acp-agents' entry onto an AiAcpClient.
 *
 * :command is split by ai-glib the way a shell would, with no shell
 * run, so "gemini --experimental-acp" works and "$HOME/x | y" does not.
 * An entry without one runs $AI_ACP_COMMAND like bare `acp'.
 *
 * :skip-permissions and :client-fs are only touched when the entry
 * names them, so the library's own defaults (ask-and-refuse, reads
 * offered) hold for an entry that says nothing. */
static void
cmacs_ai__apply_acp_agent (Lisp_Object agent, AiAcpClient *c)
{
  const gchar *command = cmacs_ai__endpoint_string (agent, ":command");
  Lisp_Object v = Qnil;

  if (command != NULL && *command != '\0')
    ai_acp_client_set_command (c, command);
  if (cmacs_ai__plist_has (agent, ":skip-permissions", &v))
    ai_acp_client_set_skip_permissions (c, !NILP (v));
  if (cmacs_ai__plist_has (agent, ":client-fs", &v))
    ai_acp_client_set_client_fs (c, !NILP (v));
}

/* `cmacs-ai-codex-transport' onto a codex client.
 *
 * `exec' (the default, and what a void variable reads as) is left to
 * the library, so a build that never loaded cmacs-ai.el behaves exactly
 * as it did before the transport existed.  A symbol or a string is
 * accepted: the defcustom stores a symbol, a hand-written `setq' tends
 * to be a string. */
static void
cmacs_ai__apply_codex_transport (AiCodexCliClient *c)
{
  Lisp_Object v = find_symbol_value (intern ("cmacs-ai-codex-transport"));
  const gchar *name = NULL;

  if (SYMBOLP (v) && !NILP (v) && !BASE_EQ (v, Qunbound))
    name = SSDATA (SYMBOL_NAME (v));
  else if (STRINGP (v))
    name = SSDATA (v);

  if (name != NULL && strcmp (name, AI_CODEX_CLI_TRANSPORT_APP_SERVER) == 0)
    ai_codex_cli_client_set_transport (c, AI_CODEX_CLI_TRANSPORT_APP_SERVER);
}

/* ── CLI cgroups (`cmacs-ai-cli-cgroup') ─────────────────────────────
 *
 * ai-glib already stops a cancelled CLI's process group and every
 * descendant it can still see (0.16.3).  A job that called setsid() and
 * was reparented is out of reach of both; a cgroup is not, because
 * membership is inherited and cannot be left without write access to
 * the parent.  So a CLI client can be given a cgroup v2 directory of
 * its own, made here when the client is built: the child joins it
 * between fork and exec, and one write to cgroup.kill ends all of it.
 *
 * ai-glib refuses anything that is not a joinable cgroup v2 directory,
 * which is every machine without a delegated cgroup -- so a refusal is
 * logged and the client runs exactly as it would have without one.  A
 * turn is never broken by this. */

#define CMACS_AI_CGROUP_KEY        "cmacs-ai-cgroup"
#define CMACS_AI_CGROUP_RMDIR_MS   (200)
#define CMACS_AI_CGROUP_RMDIR_MAX  (25)

typedef struct
{
  gchar *dir;     /* the cgroup directory, owned */
  guint  tries;   /* rmdir attempts so far */
} CmacsAiCgroup;

static gint cmacs_ai__cgroup_serial;

/* Put TEXT in *Messages*.  Through `safe_calln' because the callers
 * promise not to signal, and `message' runs Lisp of its own. */
static void
cmacs_ai__cgroup_log (const gchar *text)
{
  safe_calln (intern ("message"), build_string ("cmacs-ai: %s"),
              build_string (text));
}

/* This Emacs's own cgroup v2 directory, from /proc/self/cgroup's
 * "0::PATH" line, or NULL.  Newly allocated. */
static gchar *
cmacs_ai__own_cgroup (void)
{
  g_autofree gchar *text = NULL;
  g_auto (GStrv) lines = NULL;
  gchar **l;

  if (!g_file_get_contents ("/proc/self/cgroup", &text, NULL, NULL))
    return NULL;
  lines = g_strsplit (text, "\n", -1);
  for (l = lines; *l != NULL; l++)
    if (g_str_has_prefix (*l, "0::/"))
      return g_build_filename ("/sys/fs/cgroup", *l + 3, NULL);
  return NULL;
}

/* Write "1" to DIR/cgroup.kill.  Async-signal-free plain syscalls and
 * no Lisp: this runs from a GObject finalizer, on whatever thread
 * dropped the last reference. */
static gboolean
cmacs_ai__cgroup_write_kill (const gchar *dir)
{
  g_autofree gchar *path = g_build_filename (dir, "cgroup.kill", NULL);
  gint fd;
  gssize n;

  fd = g_open (path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0);
  if (fd < 0)
    return FALSE;
  n = write (fd, "1", 1);
  g_close (fd, NULL);
  return n == 1;
}

static void
cmacs_ai__cgroup_free (gpointer data)
{
  CmacsAiCgroup *cg = data;

  g_free (cg->dir);
  g_free (cg);
}

/* Remove the directory once the kernel has emptied it.  cgroup.kill is
 * asynchronous -- the processes are dying, not dead -- so the first
 * rmdir after it can be EBUSY.  Bounded: a directory something else
 * keeps alive is left behind rather than polled forever. */
static gboolean
cmacs_ai__cgroup_rmdir_retry (gpointer data)
{
  CmacsAiCgroup *cg = data;

  if (g_rmdir (cg->dir) == 0 || errno == ENOENT
      || ++cg->tries >= CMACS_AI_CGROUP_RMDIR_MAX)
    return G_SOURCE_REMOVE;
  return G_SOURCE_CONTINUE;
}

/* The client is going: end whatever it left running, then remove its
 * directory. */
static void
cmacs_ai__cgroup_release (gpointer data)
{
  CmacsAiCgroup *cg = data;

  cmacs_ai__cgroup_write_kill (cg->dir);
  if (g_rmdir (cg->dir) == 0 || errno == ENOENT)
    {
      cmacs_ai__cgroup_free (cg);
      return;
    }
  g_timeout_add_full (G_PRIORITY_LOW, CMACS_AI_CGROUP_RMDIR_MS,
                      cmacs_ai__cgroup_rmdir_retry, cg,
                      cmacs_ai__cgroup_free);
}

/* Give the CLI client PROV a cgroup of its own, when `cmacs-ai-cli-cgroup'
 * asks for one: nil (none), `auto' (a child of this Emacs's own cgroup)
 * or an absolute directory (a child of that cgroup).  Never signals. */
static void
cmacs_ai__apply_cli_cgroup (gpointer prov)
{
  Lisp_Object v;
  g_autofree gchar *parent = NULL;
  g_autofree gchar *dir = NULL;
  g_autofree gchar *why = NULL;
  g_autoptr (GError) gerror = NULL;
  CmacsAiCgroup *cg;

  if (!AI_IS_CLI_CLIENT (prov)
      || g_object_get_data (G_OBJECT (prov), CMACS_AI_CGROUP_KEY) != NULL)
    return;

  v = find_symbol_value (intern ("cmacs-ai-cli-cgroup"));
  if (BASE_EQ (v, Qunbound) || NILP (v))
    return;

  if (STRINGP (v))
    {
      Lisp_Object enc = ENCODE_FILE (v);

      if (!g_path_is_absolute (SSDATA (enc)))
        {
          cmacs_ai__cgroup_log ("cmacs-ai-cli-cgroup: not an absolute "
                                "directory; running without a cgroup");
          return;
        }
      parent = g_strdup (SSDATA (enc));
    }
  else if (EQ (v, intern ("auto")))
    {
      parent = cmacs_ai__own_cgroup ();
      if (parent == NULL)
        {
          cmacs_ai__cgroup_log ("cmacs-ai-cli-cgroup: this Emacs is in no "
                                "cgroup v2; running without a cgroup");
          return;
        }
    }
  else
    {
      cmacs_ai__cgroup_log ("cmacs-ai-cli-cgroup: expected nil, `auto' or "
                            "a directory; running without a cgroup");
      return;
    }

  dir = g_strdup_printf ("%s/cmacs-ai-%ld-%d", parent, (long) getpid (),
                         g_atomic_int_add (&cmacs_ai__cgroup_serial, 1));
  if (g_mkdir (dir, 0755) != 0)
    {
      why = g_strdup_printf ("cmacs-ai-cli-cgroup: cannot make %s (%s); "
                             "running without a cgroup",
                             dir, g_strerror (errno));
      cmacs_ai__cgroup_log (why);
      return;
    }

  if (!ai_cli_client_set_cgroup (AI_CLI_CLIENT (prov), dir, &gerror))
    {
      g_rmdir (dir);
      /* claude-tmux's CLI is the tmux server's child, out of any group
       * of ours: it refuses every directory, and that is not news. */
      if (!g_error_matches (gerror, AI_ERROR, AI_ERROR_NOT_SUPPORTED))
        {
          why = g_strdup_printf ("cmacs-ai-cli-cgroup: %s; running "
                                 "without a cgroup",
                                 gerror != NULL ? gerror->message
                                                : "refused");
          cmacs_ai__cgroup_log (why);
        }
      return;
    }

  cg = g_new0 (CmacsAiCgroup, 1);
  cg->dir = g_steal_pointer (&dir);
  g_object_set_data_full (G_OBJECT (prov), CMACS_AI_CGROUP_KEY, cg,
                          cmacs_ai__cgroup_release);
}

const gchar *
cmacs_ai_cli_cgroup (gpointer prov)
{
  CmacsAiCgroup *cg;

  if (prov == NULL || !G_IS_OBJECT (prov))
    return NULL;
  cg = g_object_get_data (G_OBJECT (prov), CMACS_AI_CGROUP_KEY);
  return cg != NULL ? cg->dir : NULL;
}

gboolean
cmacs_ai_cli_cgroup_kill (gpointer prov)
{
  const gchar *dir = cmacs_ai_cli_cgroup (prov);

  return dir != NULL && cmacs_ai__cgroup_write_kill (dir);
}

/* `cmacs-ai-cli-turn-suffix': nil leaves ai-glib's own instruction
 * (AI_CLI_CLIENT_DEFAULT_TURN_SUFFIX), a string replaces it, "" sends
 * none. */
static void
cmacs_ai__apply_cli_turn_suffix (gpointer prov)
{
  Lisp_Object v;

  if (!AI_IS_CLI_CLIENT (prov))
    return;
  v = find_symbol_value (intern ("cmacs-ai-cli-turn-suffix"));
  if (STRINGP (v))
    ai_cli_client_set_turn_suffix (AI_CLI_CLIENT (prov),
                                   SSDATA (ENCODE_UTF_8 (v)));
}

/* `cmacs-ai-cli-keep-process': claude stays running between the turns of
 * a conversation.  Only claude-code can; ai-glib starts a new one whenever
 * anything it was started with changed, so this is a faster way to do the
 * same thing and never another thing. */
static void
cmacs_ai__apply_cli_keep_process (gpointer prov)
{
  Lisp_Object v;
  guint idle;

  if (!AI_IS_CLAUDE_CODE_CLIENT (prov))
    return;
  v = find_symbol_value (intern ("cmacs-ai-cli-keep-process"));
  if (BASE_EQ (v, Qunbound) || NILP (v))
    return;
  g_object_set (prov, "keep-process", TRUE, NULL);
  if (FIXNUMP (v) && XFIXNUM (v) > 0)
    {
      idle = (guint) min (XFIXNUM (v), G_MAXINT / 1000);
      g_object_set (prov, "keep-process-idle-ms", idle * 1000, NULL);
    }
}

void
cmacs_ai_apply_provider_settings (Lisp_Object sym, gpointer prov)
{
  if (prov == NULL)
    return;

  if (AI_IS_OPENAI_COMPATIBLE_CLIENT (prov))
    {
      Lisp_Object ep = cmacs_ai_openai_compatible_endpoint (sym);
      if (!NILP (ep))
        cmacs_ai__apply_endpoint (ep, prov);
    }
  else if (AI_IS_ACP_CLIENT (prov))
    {
      Lisp_Object agent = cmacs_ai_acp_agent (sym);
      if (!NILP (agent))
        cmacs_ai__apply_acp_agent (agent, AI_ACP_CLIENT (prov));
    }
  else if (AI_IS_CODEX_CLI_CLIENT (prov))
    /* Keyed on the object, not on SYM: the configured default provider
     * arrives here with no symbol at all and is a codex client all the
     * same. */
    cmacs_ai__apply_codex_transport (AI_CODEX_CLI_CLIENT (prov));

  /* Every CLI client, whatever it was built from. */
  cmacs_ai__apply_cli_turn_suffix (prov);
  cmacs_ai__apply_cli_cgroup (prov);
  cmacs_ai__apply_cli_keep_process (prov);
}

void
cmacs_ai_apply_endpoint_settings (Lisp_Object sym, gpointer prov)
{
  /* The old name, kept so a site written against it cannot end up
   * applying a third of what a provider needs. */
  cmacs_ai_apply_provider_settings (sym, prov);
}

/* ── CLI accounts (`cmacs-ai-cli-config-dirs') ──────────────────────
 *
 * A CLI agent keeps its login in a config directory: CLAUDE_CONFIG_DIR,
 * CODEX_HOME, GROK_HOME, opencode's XDG roots.  ai-glib knows which
 * variable each CLI reads (ai_cli_client_set_config_dir), so cmacs only
 * has to say which directory -- and say it at every place a client is
 * built, or a second account works in a chat and not in the harness.
 *
 * Lookup order for one client: an entry keyed by the exact symbol it was
 * built from (a user-named provider, or an alias such as `codex'), then
 * an entry keyed by ai-glib's own name for its type, so a client built
 * from the default provider (no symbol at all) still finds its account. */

/* The directory configured for SYM / PROV's type, or Qnil.  */
static Lisp_Object
cmacs_ai__cli_config_dir_for (Lisp_Object sym, gpointer prov)
{
  Lisp_Object alist, tail, canonical = Qnil;

  alist = find_symbol_value (intern ("cmacs-ai-cli-config-dirs"));
  if (!CONSP (alist))
    return Qnil;

  if (AI_IS_PROVIDER (prov))
    canonical = intern (ai_provider_type_to_string (
                          ai_provider_get_provider_type (AI_PROVIDER (prov))));

  /* Exact symbol first.  */
  if (SYMBOLP (sym) && !NILP (sym))
    for (tail = alist; CONSP (tail); tail = XCDR (tail))
      {
        Lisp_Object entry = XCAR (tail);
        if (CONSP (entry) && EQ (XCAR (entry), sym))
          return XCDR (entry);
      }

  /* Then the type's canonical name -- and `codex', the alias every
   * other table here accepts for `codex-cli'.  */
  for (tail = alist; CONSP (tail); tail = XCDR (tail))
    {
      Lisp_Object entry = XCAR (tail);
      if (!CONSP (entry))
        continue;
      if (EQ (XCAR (entry), canonical)
          || (EQ (canonical, intern ("codex-cli"))
              && EQ (XCAR (entry), intern ("codex"))))
        return XCDR (entry);
    }
  return Qnil;
}

gchar *
cmacs_ai_apply_cli_config_dir (Lisp_Object sym, gpointer prov)
{
  Lisp_Object dir, enc;
  g_autoptr (GError) gerror = NULL;
  const gchar *type_name;

  if (prov == NULL)
    return NULL;
  dir = cmacs_ai__cli_config_dir_for (sym, prov);
  if (NILP (dir))
    return NULL;

  type_name = G_OBJECT_TYPE_NAME (prov);

  if (!STRINGP (dir))
    return g_strdup_printf ("cmacs-ai-cli-config-dirs: the entry for %s "
                            "is not a directory name", type_name);

  /* An HTTP provider spawns nothing, so there is no account to move:
   * say so rather than leave the user believing two logins exist.  */
  if (!AI_IS_CLI_CLIENT (prov))
    return g_strdup_printf ("cmacs-ai-cli-config-dirs: %s is an HTTP "
                            "provider; a config directory only applies "
                            "to CLI agents", type_name);

  if (!ai_cli_client_supports_config_dir (AI_CLI_CLIENT (prov)))
    return g_strdup_printf ("cmacs-ai-cli-config-dirs: %s cannot run "
                            "under a separate account (it keeps its "
                            "login under $HOME)", type_name);

  enc = ENCODE_FILE (Fexpand_file_name (dir, Qnil));
  if (!ai_cli_client_set_config_dir (AI_CLI_CLIENT (prov), SSDATA (enc),
                                     &gerror))
    return g_strdup_printf ("cmacs-ai-cli-config-dirs: %s",
                            gerror != NULL ? gerror->message
                                           : "could not set the directory");
  return NULL;
}

static AiProvider *cmacs_ai__make_client_1 (Lisp_Object provider_sym);

/* Build the client for PROVIDER_SYM, fully configured.  The table is
 * `cmacs_ai__make_client_1'; this wrapper is what guarantees the
 * settings a type alone does not carry (an ACP agent's command, the
 * codex transport) are applied on this path as they are on the two
 * factory paths in cmacs-ai-stream.c and cmacs-ai-harness.c. */
static AiProvider *
cmacs_ai__make_client (Lisp_Object provider_sym)
{
  AiProvider *p = cmacs_ai__make_client_1 (provider_sym);

  if (p != NULL)
    cmacs_ai_apply_provider_settings (provider_sym, p);
  return p;
}

static AiProvider *
cmacs_ai__make_client_1 (Lisp_Object provider_sym)
{
  /* The shared config, not the private one a bare _new () makes: that is
   * what `cmacs-ai-config-set-api-key' and its siblings set.  A client
   * with a config of its own reads only the environment and the file, so
   * a key set from Lisp was silently not sent. */
  AiConfig *config = ai_config_get_default ();

  if (EQ (provider_sym, intern ("claude")))
    return AI_PROVIDER (ai_claude_client_new_with_config (config));
  if (EQ (provider_sym, intern ("openai")))
    return AI_PROVIDER (ai_openai_client_new_with_config (config));
  if (EQ (provider_sym, intern ("gemini")))
    return AI_PROVIDER (ai_gemini_client_new_with_config (config));
  if (EQ (provider_sym, intern ("grok")))
    return AI_PROVIDER (ai_grok_client_new_with_config (config));
  if (EQ (provider_sym, intern ("ollama")))
    return AI_PROVIDER (ai_ollama_client_new_with_config (config));
  if (EQ (provider_sym, intern ("claude-code")))
    return AI_PROVIDER (ai_claude_code_client_new_with_config (config));
  if (EQ (provider_sym, intern ("opencode")))
    return AI_PROVIDER (ai_opencode_client_new_with_config (config));
  if (EQ (provider_sym, intern ("claude-tmux")))
    return AI_PROVIDER (ai_claude_tmux_client_new_with_config (config));
  if (EQ (provider_sym, intern ("grok-build")))
    return AI_PROVIDER (ai_grok_build_client_new_with_config (config));
  if (EQ (provider_sym, intern ("antigravity")))
    return AI_PROVIDER (ai_antigravity_client_new_with_config (config));
  if (EQ (provider_sym, intern ("cursor")))
    return AI_PROVIDER (ai_cursor_client_new_with_config (config));
  if (EQ (provider_sym, intern ("codex-cli"))
      || EQ (provider_sym, intern ("codex")))
    return AI_PROVIDER (ai_codex_cli_client_new_with_config (config));
  if (cmacs_ai_openai_compatible_symbol_p (provider_sym))
    return AI_PROVIDER (ai_openai_compatible_client_new_with_config (config));
  {
    /* A user-named endpoint: one AiOpenAICompatibleClient configured
     * from its entry, so `my-vllm' is a provider everywhere a built-in
     * name is.  Properties are set rather than left to ai-glib's
     * fallback chain precisely so two endpoints can differ -- the
     * environment and AiConfig hold one URL between them. */
    Lisp_Object ep = cmacs_ai_openai_compatible_endpoint (provider_sym);
    if (!NILP (ep))
      return AI_PROVIDER (cmacs_ai__openai_compatible_from_endpoint (ep));
  }
  /* ACP, bare or named.  The named agent's command line is applied by
   * the wrapper above, from the same alist entry this test just found;
   * bare `acp' is left to $AI_ACP_COMMAND. */
  if (cmacs_ai_acp_symbol_p (provider_sym)
      || !NILP (cmacs_ai_acp_agent (provider_sym)))
    return AI_PROVIDER (ai_acp_client_new_with_config (config));
  return NULL;
}

/* ── Type-routed setters/getters ────────────────────────────────────
 *
 * The registry holds AiProvider implementors of two unrelated GObject
 * hierarchies: AiClient (HTTP API providers) and AiCliClient
 * (claude-code / opencode / claude-tmux / grok-build / antigravity /
 * cursor / codex-cli).  Calling
 * ai_client_* on a CLI client is a CRITICAL + silent no-op, so every
 * property access routes on the instance type. */

static void
cmacs_ai__provider_set_model (gpointer p, const gchar *model)
{
  if (AI_IS_CLIENT (p))
    ai_client_set_model (AI_CLIENT (p), model);
  else if (AI_IS_CLI_CLIENT (p))
    ai_cli_client_set_model (AI_CLI_CLIENT (p), model);
}

static const gchar *
cmacs_ai__provider_get_model (gpointer p)
{
  if (AI_IS_CLIENT (p))
    return ai_client_get_model (AI_CLIENT (p));
  if (AI_IS_CLI_CLIENT (p))
    return ai_cli_client_get_model (AI_CLI_CLIENT (p));
  return NULL;
}

static void
cmacs_ai__provider_set_system_prompt (gpointer p, const gchar *prompt)
{
  if (AI_IS_CLIENT (p))
    ai_client_set_system_prompt (AI_CLIENT (p), prompt);
  else if (AI_IS_CLI_CLIENT (p))
    ai_cli_client_set_system_prompt (AI_CLI_CLIENT (p), prompt);
}

static void
cmacs_ai__provider_set_max_tokens (gpointer p, gint max)
{
  if (AI_IS_CLIENT (p))
    ai_client_set_max_tokens (AI_CLIENT (p), max);
  else if (AI_IS_CLI_CLIENT (p))
    ai_cli_client_set_max_tokens (AI_CLI_CLIENT (p), max);
}

/* ── DEFUNs ─────────────────────────────────────────────────────── */

DEFUN ("cmacs-ai-client-new", Fcmacs_ai_client_new,
       Scmacs_ai_client_new, 1, 2, 0,
       doc: /* Create an ai-glib client for PROVIDER.
PROVIDER is one of the symbols: claude, openai, gemini, grok, ollama,
claude-code, opencode, claude-tmux, grok-build, antigravity, cursor,
codex-cli, acp.  Also any name in `cmacs-ai-openai-compatible-endpoints',
which is an OpenAI-compatible HTTP server of your own, or in
`cmacs-ai-acp-agents', which is an ACP agent with its own command line.
Optional MODEL is a
string (passed to `ai-client-set-model').  Returns an integer handle.
Free with `cmacs-ai-client-free'.  */)
  (Lisp_Object provider, Lisp_Object model)
{
  CHECK_SYMBOL (provider);
  AiProvider *p = cmacs_ai__make_client (provider);
  if (p == NULL)
    error ("cmacs-ai: unknown provider %s", SSDATA (SYMBOL_NAME (provider)));
  {
    gchar *why = cmacs_ai_apply_cli_config_dir (provider, p);
    if (why != NULL)
      {
        Lisp_Object msg = build_string (why);
        g_free (why);
        g_object_unref (p);
        xsignal1 (Quser_error, msg);
      }
  }
  if (!NILP (model))
    {
      CHECK_STRING (model);
      cmacs_ai__provider_set_model (p, SSDATA (model));
    }
  guint h = cmacs_ai_client_register (p);
  g_object_unref (p);   /* registry holds the only ref now */
  return make_uint (h);
}

DEFUN ("cmacs-ai-client-free", Fcmacs_ai_client_free,
       Scmacs_ai_client_free, 1, 1, 0,
       doc: /* Free client HANDLE.  No-op if HANDLE is unknown.  */)
  (Lisp_Object handle)
{
  CHECK_FIXNAT (handle);
  cmacs_ai_client_unregister (XFIXNUM (handle));
  return Qt;
}

DEFUN ("cmacs-ai-client-set-model", Fcmacs_ai_client_set_model,
       Scmacs_ai_client_set_model, 2, 2, 0,
       doc: /* Set MODEL on client HANDLE.  */)
  (Lisp_Object handle, Lisp_Object model)
{
  CHECK_FIXNAT (handle);
  CHECK_STRING (model);
  gpointer c = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (c == NULL) error ("cmacs-ai: bad client handle");
  cmacs_ai__provider_set_model (c, SSDATA (model));
  return Qt;
}

DEFUN ("cmacs-ai-client-get-model", Fcmacs_ai_client_get_model,
       Scmacs_ai_client_get_model, 1, 1, 0,
       doc: /* Return MODEL string for client HANDLE, or nil if unset.  */)
  (Lisp_Object handle)
{
  CHECK_FIXNAT (handle);
  gpointer c = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (c == NULL) error ("cmacs-ai: bad client handle");
  const gchar *m = cmacs_ai__provider_get_model (c);
  return m ? build_string (m) : Qnil;
}

DEFUN ("cmacs-ai-client-effective-model",
       Fcmacs_ai_client_effective_model,
       Scmacs_ai_client_effective_model, 1, 1, 0,
       doc: /* Return the model the client will actually use.
If a model was explicitly set via `cmacs-ai-client-set-model', returns
that.  Otherwise returns the provider's compiled-in default (from
`ai_provider_get_default_model').  Returns nil only if neither is
available.  */)
  (Lisp_Object handle)
{
  CHECK_FIXNAT (handle);
  gpointer c = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (c == NULL) error ("cmacs-ai: bad client handle");
  const gchar *m = cmacs_ai__provider_get_model (c);
  if (m == NULL || *m == '\0')
    m = ai_provider_get_default_model (AI_PROVIDER (c));
  return (m && *m) ? build_string (m) : Qnil;
}

DEFUN ("cmacs-ai-client-provider-name",
       Fcmacs_ai_client_provider_name,
       Scmacs_ai_client_provider_name, 1, 1, 0,
       doc: /* Return the provider display name for client HANDLE
(e.g. \"Claude\", \"OpenAI\", \"Ollama\") -- the string ai-glib
itself uses, not the Elisp symbol.  */)
  (Lisp_Object handle)
{
  CHECK_FIXNAT (handle);
  gpointer c = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (c == NULL) error ("cmacs-ai: bad client handle");
  const gchar *n = ai_provider_get_name (AI_PROVIDER (c));
  return n ? build_string (n) : Qnil;
}

DEFUN ("cmacs-ai-client-set-system-prompt", Fcmacs_ai_client_set_system_prompt,
       Scmacs_ai_client_set_system_prompt, 2, 2, 0,
       doc: /* Set SYSTEM-PROMPT on client HANDLE.
A nil PROMPT clears any previously-set prompt.  */)
  (Lisp_Object handle, Lisp_Object prompt)
{
  CHECK_FIXNAT (handle);
  gpointer c = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (c == NULL) error ("cmacs-ai: bad client handle");
  if (NILP (prompt))
    cmacs_ai__provider_set_system_prompt (c, NULL);
  else
    {
      CHECK_STRING (prompt);
      cmacs_ai__provider_set_system_prompt (c, SSDATA (prompt));
    }
  return Qt;
}

DEFUN ("cmacs-ai-client-set-max-tokens", Fcmacs_ai_client_set_max_tokens,
       Scmacs_ai_client_set_max_tokens, 2, 2, 0,
       doc: /* Set max output tokens on client HANDLE.  */)
  (Lisp_Object handle, Lisp_Object max)
{
  CHECK_FIXNAT (handle);
  CHECK_FIXNAT (max);
  gpointer c = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (c == NULL) error ("cmacs-ai: bad client handle");
  cmacs_ai__provider_set_max_tokens (c, XFIXNUM (max));
  return Qt;
}

DEFUN ("cmacs-ai-client-set-temperature", Fcmacs_ai_client_set_temperature,
       Scmacs_ai_client_set_temperature, 2, 2, 0,
       doc: /* Set sampling TEMPERATURE on client HANDLE (float).  */)
  (Lisp_Object handle, Lisp_Object temp)
{
  CHECK_FIXNAT (handle);
  CHECK_NUMBER (temp);
  gpointer c = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (c == NULL) error ("cmacs-ai: bad client handle");
  /* CLI providers have no sampling temperature; quietly skip. */
  if (AI_IS_CLIENT (c))
    ai_client_set_temperature (AI_CLIENT (c), XFLOATINT (temp));
  return Qt;
}

DEFUN ("cmacs-ai-client-list", Fcmacs_ai_client_list,
       Scmacs_ai_client_list, 0, 0, 0,
       doc: /* Return alist ((HANDLE . PROVIDER-NAME) ...) of live clients.  */)
  (void)
{
  Lisp_Object out = Qnil;
  g_mutex_lock (&cmacs_ai__client_mutex);
  GHashTableIter it;
  gpointer key, value;
  g_hash_table_iter_init (&it, cmacs_ai__clients);
  while (g_hash_table_iter_next (&it, &key, &value))
    {
      guint h = GPOINTER_TO_UINT (key);
      const gchar *name = ai_provider_get_name (AI_PROVIDER (value));
      out = Fcons (Fcons (make_uint (h),
                          build_string (name ? name : "?")), out);
    }
  g_mutex_unlock (&cmacs_ai__client_mutex);
  return out;
}

DEFUN ("cmacs-ai-client-cli-p", Fcmacs_ai_client_cli_p,
       Scmacs_ai_client_cli_p, 1, 1, 0,
       doc: /* Return t when HANDLE drives a command-line agent.

The CLI providers (claude-code, opencode, claude-tmux, grok-build,
antigravity, cursor, codex-cli) are
a different GObject hierarchy from the HTTP ones, and they ignore the
tools argument entirely -- ai-glib discards it.  A caller that wants the
model to have tools must therefore hand a CLI provider an MCP config
instead of registering them on an executor, and this is how it finds out
which case it is in.  */)
  (Lisp_Object handle)
{
  CHECK_FIXNAT (handle);
  gpointer p = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (p == NULL) error ("cmacs-ai: bad client handle");
  return AI_IS_CLI_CLIENT (p) ? Qt : Qnil;
}

DEFUN ("cmacs-ai-client-set-mcp-config", Fcmacs_ai_client_set_mcp_config,
       Scmacs_ai_client_set_mcp_config, 2, 2, 0,
       doc: /* Point HANDLE's CLI agent at the MCP config file PATH.

Returns t when the provider accepts one, nil when it has no such
property -- opencode and grok-build, which run only their own built-in
tools.  Setting it is how a CLI provider gets tools at all: it is passed
as --mcp-config and the agent connects to the server described there.  */)
  (Lisp_Object handle, Lisp_Object path)
{
  CHECK_FIXNAT (handle);
  CHECK_STRING (path);
  gpointer p = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (p == NULL) error ("cmacs-ai: bad client handle");
  /* Probed rather than assumed: the three CLI clients do not all carry
   * the property, and g_object_set on a missing one is a CRITICAL. */
  if (g_object_class_find_property (G_OBJECT_GET_CLASS (p),
                                    "mcp-config-path") == NULL)
    return Qnil;
  Lisp_Object enc = ENCODE_FILE (path);
  g_object_set (G_OBJECT (p), "mcp-config-path", SSDATA (enc), NULL);
  return Qt;
}

DEFUN ("cmacs-ai-client-set-working-directory",
       Fcmacs_ai_client_set_working_directory,
       Scmacs_ai_client_set_working_directory, 2, 2, 0,
       doc: /* Run HANDLE's CLI agent with DIRECTORY as its working directory.

Returns t for a CLI provider, nil for an HTTP one, which has no
subprocess to place anywhere.

This is how a command-line agent finds its project: CLAUDE.md, the
.claude directory, a project MCP config and the repository itself are all
resolved relative to where the process starts, so an agent launched in
the wrong directory is a different agent.  */)
  (Lisp_Object handle, Lisp_Object directory)
{
  CHECK_FIXNAT (handle);
  CHECK_STRING (directory);
  gpointer p = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (p == NULL) error ("cmacs-ai: bad client handle");
  if (!AI_IS_CLI_CLIENT (p)) return Qnil;
  Lisp_Object enc = ENCODE_FILE (Fexpand_file_name (directory, Qnil));
  ai_cli_client_set_working_directory (AI_CLI_CLIENT (p), SSDATA (enc));
  return Qt;
}

DEFUN ("cmacs-ai-client-working-directory",
       Fcmacs_ai_client_working_directory,
       Scmacs_ai_client_working_directory, 1, 1, 0,
       doc: /* Return where HANDLE's CLI agent runs, or nil.  */)
  (Lisp_Object handle)
{
  CHECK_FIXNAT (handle);
  gpointer p = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (p == NULL) error ("cmacs-ai: bad client handle");
  if (!AI_IS_CLI_CLIENT (p)) return Qnil;
  const gchar *wd = ai_cli_client_get_working_directory (AI_CLI_CLIENT (p));
  return wd ? DECODE_FILE (build_unibyte_string (wd)) : Qnil;
}

DEFUN ("cmacs-ai-client-set-skip-permissions",
       Fcmacs_ai_client_set_skip_permissions,
       Scmacs_ai_client_set_skip_permissions, 2, 2, 0,
       doc: /* Let HANDLE's CLI agent use its tools without asking.  ENABLE is a boolean.

Returns t for a CLI provider, nil for an HTTP one, which has no such
notion.

Necessary rather than merely convenient.  A command-line agent run
non-interactively cannot be asked to approve anything: there is nobody at
a prompt, so every tool that would need approval is simply unavailable to
it.  The visible symptom is an agent that can see cmacs's tools listed
and reports it has no way to call them.

For claude this emits --dangerously-skip-permissions; for opencode it
sets OPENCODE_PERMISSION to allow-all; for grok-build it emits
--permission-mode bypassPermissions.  The tools an agent may reach are
already bounded by the capability token in its MCP config, which is the
gate that actually matters -- this only stops it asking about the ones it
was granted.

grok-build is the one exception worth knowing: its bypass ALSO lifts
grok's own sandbox, so on that provider the client's working directory
(see `cmacs-ai-client-set-working-directory') is the only remaining
bound on what the agent can reach.  */)
  (Lisp_Object handle, Lisp_Object enable)
{
  CHECK_FIXNAT (handle);
  gpointer p = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (p == NULL) error ("cmacs-ai: bad client handle");
  if (!AI_IS_CLI_CLIENT (p)) return Qnil;
  if (g_object_class_find_property (G_OBJECT_GET_CLASS (p),
                                    "skip-permissions") == NULL)
    return Qnil;
  g_object_set (G_OBJECT (p), "skip-permissions",
                NILP (enable) ? FALSE : TRUE, NULL);
  return Qt;
}

DEFUN ("cmacs-ai-client-set-cli-option",
       Fcmacs_ai_client_set_cli_option,
       Scmacs_ai_client_set_cli_option, 3, 3, 0,
       doc: /* Set GObject property NAME of HANDLE's CLI client to VALUE.

NAME is the property's string name as the provider declares it, for
claude-code e.g. "bare", "permission-mode", "append-system-prompt",
"exclude-dynamic-system-prompt-sections" or "max-budget-usd".  VALUE is
coerced to the property's type: a string for string properties, nil/non-nil
for booleans, a number for integers and doubles.

Returns t when the property was set, nil when HANDLE is not a CLI client
or the provider has no property called NAME -- so a caller can offer a
flag one provider knows without breaking on one that does not.  Signals
on a VALUE the property cannot take.

This exists so an Elisp caller can reach every knob a CLI client exposes
without a DEFUN per knob; the per-knob DEFUNs above remain for the ones
common enough to deserve documentation of their own.  */)
  (Lisp_Object handle, Lisp_Object name, Lisp_Object value)
{
  CHECK_FIXNAT (handle);
  CHECK_STRING (name);
  gpointer p = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (p == NULL) error ("cmacs-ai: bad client handle");
  if (!AI_IS_CLI_CLIENT (p)) return Qnil;

  GParamSpec *pspec = g_object_class_find_property (G_OBJECT_GET_CLASS (p),
                                                    SSDATA (name));
  if (pspec == NULL || !(pspec->flags & G_PARAM_WRITABLE))
    return Qnil;

  GType type = G_PARAM_SPEC_VALUE_TYPE (pspec);
  if (type == G_TYPE_STRING)
    {
      if (!NILP (value)) CHECK_STRING (value);
      g_object_set (G_OBJECT (p), SSDATA (name),
                    NILP (value) ? NULL : SSDATA (value), NULL);
    }
  else if (type == G_TYPE_BOOLEAN)
    g_object_set (G_OBJECT (p), SSDATA (name), NILP (value) ? FALSE : TRUE,
                  NULL);
  else if (type == G_TYPE_DOUBLE)
    {
      CHECK_NUMBER (value);
      g_object_set (G_OBJECT (p), SSDATA (name), XFLOATINT (value), NULL);
    }
  else if (type == G_TYPE_INT)
    {
      CHECK_FIXNUM (value);
      g_object_set (G_OBJECT (p), SSDATA (name), (gint) XFIXNUM (value), NULL);
    }
  else if (type == G_TYPE_UINT)
    {
      CHECK_FIXNAT (value);
      g_object_set (G_OBJECT (p), SSDATA (name), (guint) XFIXNAT (value),
                    NULL);
    }
  else
    error ("cmacs-ai: property %s has a type this setter cannot coerce",
           SSDATA (name));
  return Qt;
}

DEFUN ("cmacs-ai-client-cli-option",
       Fcmacs_ai_client_cli_option,
       Scmacs_ai_client_cli_option, 2, 2, 0,
       doc: /* Return GObject property NAME of HANDLE's CLI client.

The reading half of `cmacs-ai-client-set-cli-option': a string property
comes back as a string or nil, a boolean as t or nil, a number as a
number.  Returns nil when HANDLE is not a CLI client, has no readable
property called NAME, or the property is of a type this cannot convert
-- so "what did this client end up configured as" can be asked without
knowing which provider it is.  For an ACP agent the interesting names
are "command", "skip-permissions" and "client-fs"; for codex,
"transport".  */)
  (Lisp_Object handle, Lisp_Object name)
{
  GValue value = G_VALUE_INIT;
  Lisp_Object out = Qnil;
  GParamSpec *pspec;
  GType type;
  gpointer p;

  CHECK_FIXNAT (handle);
  CHECK_STRING (name);
  p = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (p == NULL) error ("cmacs-ai: bad client handle");
  if (!AI_IS_CLI_CLIENT (p)) return Qnil;

  pspec = g_object_class_find_property (G_OBJECT_GET_CLASS (p), SSDATA (name));
  if (pspec == NULL || !(pspec->flags & G_PARAM_READABLE))
    return Qnil;

  type = G_PARAM_SPEC_VALUE_TYPE (pspec);
  g_value_init (&value, type);
  g_object_get_property (G_OBJECT (p), SSDATA (name), &value);

  if (type == G_TYPE_STRING)
    {
      const gchar *str = g_value_get_string (&value);
      out = str != NULL ? build_string (str) : Qnil;
    }
  else if (type == G_TYPE_BOOLEAN)
    out = g_value_get_boolean (&value) ? Qt : Qnil;
  else if (type == G_TYPE_INT)
    out = make_fixnum (g_value_get_int (&value));
  else if (type == G_TYPE_UINT)
    out = make_uint (g_value_get_uint (&value));
  else if (type == G_TYPE_DOUBLE)
    out = make_float (g_value_get_double (&value));

  g_value_unset (&value);
  return out;
}

/* ── Fork, turn suffix, cgroup (ai-glib 0.17 - 0.18.3) ───────────── */

/* HANDLE's client, or signal. */
static gpointer
cmacs_ai__client_arg (Lisp_Object handle)
{
  gpointer c;

  CHECK_FIXNAT (handle);
  c = cmacs_ai_client_lookup (XFIXNUM (handle));
  if (c == NULL)
    error ("cmacs-ai: bad client handle");
  return c;
}

DEFUN ("cmacs-ai-client-supports-fork-p",
       Fcmacs_ai_client_supports_fork_p,
       Scmacs_ai_client_supports_fork_p, 1, 1, 0,
       doc: /* Return t when HANDLE's CLI can resume its session as a copy.

True for claude-code and opencode; nil for every other CLI and for any
HTTP provider, which keeps no session of its own to copy.  */)
  (Lisp_Object handle)
{
  gpointer c = cmacs_ai__client_arg (handle);

  return (AI_IS_CLI_CLIENT (c)
          && ai_cli_client_supports_fork (AI_CLI_CLIENT (c))) ? Qt : Qnil;
}

DEFUN ("cmacs-ai-client-session-id", Fcmacs_ai_client_session_id,
       Scmacs_ai_client_session_id, 1, 1, 0,
       doc: /* Return the CLI's own session id for HANDLE, or nil.

Set by the CLI after its first turn; nil before that and for an HTTP
provider.  */)
  (Lisp_Object handle)
{
  gpointer c = cmacs_ai__client_arg (handle);
  const gchar *id;

  if (!AI_IS_CLI_CLIENT (c))
    return Qnil;
  id = ai_cli_client_get_session_id (AI_CLI_CLIENT (c));
  return (id != NULL && *id != '\0') ? build_string (id) : Qnil;
}

DEFUN ("cmacs-ai--client-keep-process", Fcmacs_ai__client_keep_process,
       Scmacs_ai__client_keep_process, 1, 1, 0,
       doc: /* Return for how many seconds HANDLE keeps its CLI running.
That is between two turns; 0 is for ever, nil is not at all.  See
`cmacs-ai-cli-keep-process'.  */)
  (Lisp_Object handle)
{
  gpointer c = cmacs_ai__client_arg (handle);
  gboolean keep = FALSE;
  guint idle = 0;

  if (!AI_IS_CLAUDE_CODE_CLIENT (c))
    return Qnil;
  g_object_get (c, "keep-process", &keep, "keep-process-idle-ms", &idle,
                NULL);
  return keep ? make_uint (idle / 1000) : Qnil;
}

DEFUN ("cmacs-ai-client-forget-session", Fcmacs_ai_client_forget_session,
       Scmacs_ai_client_forget_session, 1, 1, 0,
       doc: /* Have HANDLE's next turn start a session of its own.

A CLI keeps the conversation itself and resumes it by id, so emptying
the session here is not enough to make it forget.  Returns t, or nil for
an HTTP provider, which keeps nothing.  */)
  (Lisp_Object handle)
{
  gpointer c = cmacs_ai__client_arg (handle);
  GParamSpec *spec;

  if (!AI_IS_CLI_CLIENT (c))
    return Qnil;
  ai_cli_client_set_session_id (AI_CLI_CLIENT (c), NULL);
  ai_cli_client_set_fork_session (AI_CLI_CLIENT (c), FALSE);
  /* It would find the last session by itself. */
  spec = g_object_class_find_property (G_OBJECT_GET_CLASS (c),
                                       "continue-session");
  if (spec != NULL && (spec->flags & G_PARAM_WRITABLE) != 0)
    g_object_set (c, "continue-session", FALSE, NULL);
  return Qt;
}

DEFUN ("cmacs-ai-client-fork-from", Fcmacs_ai_client_fork_from,
       Scmacs_ai_client_fork_from, 2, 2, 0,
       doc: /* Make HANDLE's next turn continue a copy of SOURCE's CLI session.

HANDLE and SOURCE are client handles of the same CLI.  HANDLE takes
SOURCE's session id and its fork flag is set, so its next turn resumes
that session as a new one (claude-code's --fork-session, opencode's
--fork): SOURCE's own session is left as it was.  The flag is one-shot
-- a turn that succeeds clears it and HANDLE then carries the copy's id
-- and a turn that fails leaves both as they were, so the fork can be
tried again.

Signals a `user-error' when the CLI cannot fork, when the two are not
the same CLI, or when SOURCE has no session yet (nothing was said in
it).  Returns the session id forked from.  */)
  (Lisp_Object handle, Lisp_Object source)
{
  gpointer c = cmacs_ai__client_arg (handle);
  gpointer s = cmacs_ai__client_arg (source);
  const gchar *id;

  if (c == s)
    xsignal1 (Quser_error,
              build_string ("A session is forked into another client"));
  if (!AI_IS_CLI_CLIENT (s) || !AI_IS_CLI_CLIENT (c))
    xsignal1 (Quser_error,
              build_string ("Only a CLI agent keeps a session to fork"));
  if (G_OBJECT_TYPE (c) != G_OBJECT_TYPE (s))
    xsignal1 (Quser_error,
              build_string ("A session is forked into the same CLI"));
  if (!ai_cli_client_supports_fork (AI_CLI_CLIENT (s)))
    xsignal1 (Quser_error,
              build_string ("This CLI cannot fork a session "
                            "(claude-code and opencode can)"));
  id = ai_cli_client_get_session_id (AI_CLI_CLIENT (s));
  if (id == NULL || *id == '\0')
    xsignal1 (Quser_error,
              build_string ("Nothing to fork yet: the CLI has no session "
                            "until its first answer"));

  ai_cli_client_set_session_id (AI_CLI_CLIENT (c), id);
  ai_cli_client_set_fork_session (AI_CLI_CLIENT (c), TRUE);
  return build_string (id);
}

DEFUN ("cmacs-ai-client-fork-pending-p", Fcmacs_ai_client_fork_pending_p,
       Scmacs_ai_client_fork_pending_p, 1, 1, 0,
       doc: /* Return t when HANDLE's next turn will fork its CLI session.  */)
  (Lisp_Object handle)
{
  gpointer c = cmacs_ai__client_arg (handle);

  return (AI_IS_CLI_CLIENT (c)
          && ai_cli_client_get_fork_session (AI_CLI_CLIENT (c))) ? Qt : Qnil;
}

DEFUN ("cmacs-ai-client-set-turn-suffix", Fcmacs_ai_client_set_turn_suffix,
       Scmacs_ai_client_set_turn_suffix, 2, 2, 0,
       doc: /* Set the text HANDLE's CLI appends to every turn's prompt.

SUFFIX nil restores ai-glib's own instruction (always end a turn with a
plain text answer); "" sends nothing; any other string is sent verbatim,
so start it with two newlines to keep it apart from what you wrote.
Takes effect from the next turn.  The default for new clients is
`cmacs-ai-cli-turn-suffix'.

Signals an error when HANDLE is an HTTP provider, which sends no such
text.  */)
  (Lisp_Object handle, Lisp_Object suffix)
{
  gpointer c = cmacs_ai__client_arg (handle);

  if (!NILP (suffix))
    CHECK_STRING (suffix);
  if (!AI_IS_CLI_CLIENT (c))
    error ("cmacs-ai: only a CLI client appends a turn suffix");
  ai_cli_client_set_turn_suffix (AI_CLI_CLIENT (c),
                                 NILP (suffix) ? NULL
                                 : SSDATA (ENCODE_UTF_8 (suffix)));
  return suffix;
}

DEFUN ("cmacs-ai-client-turn-suffix", Fcmacs_ai_client_turn_suffix,
       Scmacs_ai_client_turn_suffix, 1, 1, 0,
       doc: /* Return the text HANDLE's CLI actually appends to a turn.

The default instruction when none was set, "" when it was set empty.
nil for an HTTP provider.  */)
  (Lisp_Object handle)
{
  gpointer c = cmacs_ai__client_arg (handle);

  if (!AI_IS_CLI_CLIENT (c))
    return Qnil;
  return build_string (
    ai_cli_client_get_effective_turn_suffix (AI_CLI_CLIENT (c)));
}

DEFUN ("cmacs-ai-client-cgroup", Fcmacs_ai_client_cgroup,
       Scmacs_ai_client_cgroup, 1, 1, 0,
       doc: /* Return the cgroup directory HANDLE's CLI runs in, or nil.

nil unless `cmacs-ai-cli-cgroup' asked for one when the client was made
and ai-glib accepted it.  */)
  (Lisp_Object handle)
{
  const gchar *dir = cmacs_ai_cli_cgroup (cmacs_ai__client_arg (handle));

  return dir != NULL ? DECODE_FILE (build_unibyte_string (dir)) : Qnil;
}

void syms_of_cmacs_ai_client_defuns (void);
void
syms_of_cmacs_ai_client_defuns (void)
{
  defsubr (&Scmacs_ai_client_new);
  defsubr (&Scmacs_ai_client_free);
  defsubr (&Scmacs_ai_client_set_model);
  defsubr (&Scmacs_ai_client_get_model);
  defsubr (&Scmacs_ai_client_effective_model);
  defsubr (&Scmacs_ai_client_provider_name);
  defsubr (&Scmacs_ai_client_set_system_prompt);
  defsubr (&Scmacs_ai_client_set_max_tokens);
  defsubr (&Scmacs_ai_client_set_temperature);
  defsubr (&Scmacs_ai_client_list);
  defsubr (&Scmacs_ai_client_cli_p);
  defsubr (&Scmacs_ai_client_set_mcp_config);
  defsubr (&Scmacs_ai_client_set_working_directory);
  defsubr (&Scmacs_ai_client_working_directory);
  defsubr (&Scmacs_ai_client_set_skip_permissions);
  defsubr (&Scmacs_ai_client_set_cli_option);
  defsubr (&Scmacs_ai_client_cli_option);
  defsubr (&Scmacs_ai_client_supports_fork_p);
  defsubr (&Scmacs_ai_client_session_id);
  defsubr (&Scmacs_ai_client_forget_session);
  defsubr (&Scmacs_ai__client_keep_process);
  defsubr (&Scmacs_ai_client_fork_from);
  defsubr (&Scmacs_ai_client_fork_pending_p);
  defsubr (&Scmacs_ai_client_set_turn_suffix);
  defsubr (&Scmacs_ai_client_turn_suffix);
  defsubr (&Scmacs_ai_client_cgroup);
}

#endif /* HAVE_CMACS_AI */
