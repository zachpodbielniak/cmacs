/* cmacs-ai-config.c --- AiConfig wrappers exposed to Elisp.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Lets Elisp set per-provider API keys, base URLs, and timeouts
 * without round-tripping through ai-glib's YAML config file (though
 * the YAML file is still honored: precedence is env vars > YAML >
 * built-in defaults, and these DEFUNs override at the top of the
 * chain by mutating the global AiConfig singleton). */

#include <config.h>

#ifdef HAVE_CMACS_AI

#include "lisp.h"
#include "cmacs-ai.h"

#include <ai-glib.h>
#include <glib.h>

/* ── User-defined OpenAI-compatible endpoints ──────────────────────── */

bool
cmacs_ai_openai_compatible_symbol_p (Lisp_Object sym)
{
  /* `http' is ai-glib's own alias for the same provider; accepting it
   * here keeps the two spellings interchangeable in cmacs too. */
  return EQ (sym, intern ("openai-compatible")) || EQ (sym, intern ("http"));
}

Lisp_Object
cmacs_ai_openai_compatible_endpoint (Lisp_Object sym)
{
  Lisp_Object alist, tail;

  if (!SYMBOLP (sym) || NILP (sym))
    return Qnil;

  /* find_symbol_value rather than Fsymbol_value: the variable is
   * defined in Elisp that may not be loaded yet, and a void variable
   * must read as "no endpoints", not signal. */
  alist = find_symbol_value (intern ("cmacs-ai-openai-compatible-endpoints"));
  if (!CONSP (alist))
    return Qnil;

  for (tail = alist; CONSP (tail); tail = XCDR (tail))
    {
      Lisp_Object entry = XCAR (tail);
      if (CONSP (entry) && EQ (XCAR (entry), sym))
        return XCDR (entry);
    }
  return Qnil;
}

/* ── User-defined ACP agents ───────────────────────────────────────── */

bool
cmacs_ai_acp_symbol_p (Lisp_Object sym)
{
  /* `acp-agent' is ai-glib's own alias; accepted for the same reason
   * `http' is above. */
  return EQ (sym, intern ("acp")) || EQ (sym, intern ("acp-agent"));
}

Lisp_Object
cmacs_ai_acp_agent (Lisp_Object sym)
{
  Lisp_Object alist, tail;

  if (!SYMBOLP (sym) || NILP (sym))
    return Qnil;

  /* A plain cell read, like the endpoint lookup: void reads as "no
   * agents" rather than signalling. */
  alist = find_symbol_value (intern ("cmacs-ai-acp-agents"));
  if (!CONSP (alist))
    return Qnil;

  for (tail = alist; CONSP (tail); tail = XCDR (tail))
    {
      Lisp_Object entry = XCAR (tail);
      /* An entry with an empty plist is still an agent (it runs
       * $AI_ACP_COMMAND), so the entry itself is the answer's witness:
       * return a non-nil plist even then. */
      if (CONSP (entry) && EQ (XCAR (entry), sym))
        return NILP (XCDR (entry))
               ? list2 (intern (":command"), Qnil)
               : XCDR (entry);
    }
  return Qnil;
}

AiProviderType
cmacs_ai_provider_type_from_symbol (Lisp_Object sym)
{
  if (EQ (sym, intern ("claude")))       return AI_PROVIDER_CLAUDE;
  if (EQ (sym, intern ("openai")))       return AI_PROVIDER_OPENAI;
  if (EQ (sym, intern ("gemini")))       return AI_PROVIDER_GEMINI;
  if (EQ (sym, intern ("grok")))         return AI_PROVIDER_GROK;
  if (EQ (sym, intern ("ollama")))       return AI_PROVIDER_OLLAMA;
  if (EQ (sym, intern ("claude-code"))) return AI_PROVIDER_CLAUDE_CODE;
  if (EQ (sym, intern ("opencode")))    return AI_PROVIDER_OPENCODE;
  if (EQ (sym, intern ("claude-tmux")))  return AI_PROVIDER_CLAUDE_TMUX;
  /* grok-build is the agentic `grok' CLI; `grok' above is the xAI
   * HTTP API.  Two different backends, deliberately two symbols.
   * grok-4.7 is valid on both; grok-4.7-build-fast is CLI-only.  */
  if (EQ (sym, intern ("grok-build")))   return AI_PROVIDER_GROK_BUILD;
  if (EQ (sym, intern ("antigravity")))  return AI_PROVIDER_ANTIGRAVITY;
  if (EQ (sym, intern ("cursor")))       return AI_PROVIDER_CURSOR;
  if (EQ (sym, intern ("codex-cli"))
      || EQ (sym, intern ("codex")))     return AI_PROVIDER_CODEX_CLI;
  if (cmacs_ai_openai_compatible_symbol_p (sym))
    return AI_PROVIDER_OPENAI_COMPATIBLE;
  /* A name from `cmacs-ai-openai-compatible-endpoints' is that provider
   * with its own base URL and key, so it maps to the same type. */
  if (!NILP (cmacs_ai_openai_compatible_endpoint (sym)))
    return AI_PROVIDER_OPENAI_COMPATIBLE;
  /* ACP: any agent speaking the Agent Client Protocol.  Bare `acp'
   * runs $AI_ACP_COMMAND; a name from `cmacs-ai-acp-agents' is the same
   * type with its own command line.  Checked after the endpoints, so a
   * name defined in both alists stays what it was before ACP existed. */
  if (cmacs_ai_acp_symbol_p (sym))
    return AI_PROVIDER_ACP;
  if (!NILP (cmacs_ai_acp_agent (sym)))
    return AI_PROVIDER_ACP;
  error ("cmacs-ai: unknown provider %s", SSDATA (SYMBOL_NAME (sym)));
}

/* Kept as the file-local spelling the DEFUNs below already use. */
static AiProviderType
cmacs_ai__provider_from_symbol (Lisp_Object sym)
{
  return cmacs_ai_provider_type_from_symbol (sym);
}

/* Give PROV, built by an AiSimple around a config of its own, what was
 * set on the shared one: `ai_simple_new_with_provider' takes no config.
 * CLI clients read none of this. */
void
cmacs_ai_config_apply_to (gpointer prov, AiProviderType type)
{
  AiConfig *shared = ai_config_get_default ();
  AiConfig *own;

  if (!AI_IS_CLIENT (prov))
    return;
  own = ai_client_get_config (AI_CLIENT (prov));
  if (own == NULL || own == shared)
    return;
  ai_config_set_api_key (own, type, ai_config_get_api_key (shared, type));
  ai_config_set_base_url (own, type, ai_config_get_base_url (shared, type));
  ai_config_set_timeout (own, ai_config_get_timeout (shared));
  ai_config_set_max_retries (own, ai_config_get_max_retries (shared));
}

DEFUN ("cmacs-ai-config-set-api-key",
       Fcmacs_ai_config_set_api_key,
       Scmacs_ai_config_set_api_key, 2, 2, 0,
       doc: /* Set API KEY for PROVIDER on the default AiConfig.
Every client of PROVIDER uses it from its next request on, those already
made included.  It wins over the environment and ai-glib's own file.
KEY nil forgets it, and those count again.

A server named in `cmacs-ai-openai-compatible-endpoints' never gets it.  */)
  (Lisp_Object provider, Lisp_Object key)
{
  CHECK_SYMBOL (provider);
  if (!NILP (key))
    CHECK_STRING (key);
  AiConfig *cfg = ai_config_get_default ();
  ai_config_set_api_key (cfg,
                         cmacs_ai__provider_from_symbol (provider),
                         NILP (key) ? NULL : SSDATA (key));
  return Qt;
}

DEFUN ("cmacs-ai-config-set-base-url",
       Fcmacs_ai_config_set_base_url,
       Scmacs_ai_config_set_base_url, 2, 2, 0,
       doc: /* Set BASE-URL for PROVIDER on the default AiConfig.
It reaches clients the way a key does (`cmacs-ai-config-set-api-key').
URL nil forgets it.  `cmacs-ai-config-base-url' says what is in force.  */)
  (Lisp_Object provider, Lisp_Object url)
{
  CHECK_SYMBOL (provider);
  if (!NILP (url))
    CHECK_STRING (url);
  AiConfig *cfg = ai_config_get_default ();
  ai_config_set_base_url (cfg,
                          cmacs_ai__provider_from_symbol (provider),
                          NILP (url) ? NULL : SSDATA (url));
  return Qt;
}

DEFUN ("cmacs-ai-config-base-url",
       Fcmacs_ai_config_base_url,
       Scmacs_ai_config_base_url, 1, 1, 0,
       doc: /* Return the base URL requests to PROVIDER go to, a string.
That is what `cmacs-ai-config-set-base-url' set, else the environment's,
else the built-in one.  Nil when there is none, as for the providers that
run a program instead.  */)
  (Lisp_Object provider)
{
  const gchar *url;

  CHECK_SYMBOL (provider);
  url = ai_config_get_base_url (ai_config_get_default (),
                                cmacs_ai__provider_from_symbol (provider));
  return url != NULL ? build_string (url) : Qnil;
}

DEFUN ("cmacs-ai-config-set-timeout",
       Fcmacs_ai_config_set_timeout,
       Scmacs_ai_config_set_timeout, 1, 1, 0,
       doc: /* Set SECONDS network timeout on the default AiConfig.  */)
  (Lisp_Object seconds)
{
  CHECK_FIXNAT (seconds);
  ai_config_set_timeout (ai_config_get_default (), XFIXNUM (seconds));
  return Qt;
}

DEFUN ("cmacs-ai-config-set-default-provider",
       Fcmacs_ai_config_set_default_provider,
       Scmacs_ai_config_set_default_provider, 1, 1, 0,
       doc: /* Set default PROVIDER (symbol) for `cmacs-ai-prompt-sync'
and `ai_simple_new'.  */)
  (Lisp_Object provider)
{
  CHECK_SYMBOL (provider);
  ai_config_set_default_provider (ai_config_get_default (),
                                  cmacs_ai__provider_from_symbol (provider));
  return Qt;
}

DEFUN ("cmacs-ai-config-set-default-model",
       Fcmacs_ai_config_set_default_model,
       Scmacs_ai_config_set_default_model, 1, 1, 0,
       doc: /* Set default MODEL (string) for `ai_simple_new'.  */)
  (Lisp_Object model)
{
  CHECK_STRING (model);
  ai_config_set_default_model (ai_config_get_default (), SSDATA (model));
  return Qt;
}

void syms_of_cmacs_ai_config_defuns (void);
void
syms_of_cmacs_ai_config_defuns (void)
{
  defsubr (&Scmacs_ai_config_set_api_key);
  defsubr (&Scmacs_ai_config_set_base_url);
  defsubr (&Scmacs_ai_config_base_url);
  defsubr (&Scmacs_ai_config_set_timeout);
  defsubr (&Scmacs_ai_config_set_default_provider);
  defsubr (&Scmacs_ai_config_set_default_model);
}

#endif /* HAVE_CMACS_AI */
