/*
 * cmacs-mcp-prompts.c — MCP prompt templates for Emacs
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */

#include <config.h>

#ifdef HAVE_CMACS_MCP

#include "lisp.h"
#include "cmacs-mcp-tools.h"
#include "cmacs-eval-dispatch.h"

/* ── Helpers ──────────────────────────────────────────────────────── */

/* EXPR's value as text, or NULL when it signalled.  Every section of a
   prompt is optional, so an error only leaves its section out; it is
   dropped here because one GError shared by several evals is set twice
   by the second failure.  A string comes back verbatim, not printed.  */
static gchar *
prompt_eval (const gchar *expr)
{
  g_autoptr (GError) error = NULL;

  return cmacs_dispatch_eval_string (expr, &error);
}

/* BUFFER described by BODY, a Lisp form evaluated inside it, or NULL.

   BUFFER is a name a client sent, or NULL for the current buffer.  It is
   data: it reaches the form only through cmacs_dispatch_lisp_escape.

   CMACS redact: the same question the buffer:// resource asks, before
   anything is read, in the same form -- so whatever goes wrong with the
   rules is a refusal.  An excluded buffer reads like one that does not
   exist.  */
static gchar *
prompt_buffer (const gchar *buffer, const gchar *body)
{
  g_autofree gchar *ename = cmacs_dispatch_lisp_escape (buffer);
  g_autofree gchar *expr = g_strdup_printf (
    "(let ((buf %s%s%s))"
    "  (require 'cmacs-redact)"
    "  (cmacs-redact-resource-guard \"buffer\" buf)"
    "  (with-current-buffer buf %s))",
    buffer != NULL ? "\"" : "",
    buffer != NULL ? ename : "(buffer-name (current-buffer))",
    buffer != NULL ? "\"" : "",
    body);

  return prompt_eval (expr);
}

/* ── debug_session ────────────────────────────────────────────────── */

static McpPromptResult *
handle_debug_session (McpServer  *server,
                      const gchar *name,
                      GHashTable  *arguments,
                      gpointer     user_data)
{
  const gchar *error_message, *buffer;
  GString *text;
  McpPromptResult *result;
  McpPromptMessage *msg;

  (void) server;
  (void) name;
  (void) user_data;

  error_message = arguments
    ? g_hash_table_lookup (arguments, "error_message")
    : NULL;
  buffer = arguments
    ? g_hash_table_lookup (arguments, "buffer")
    : NULL;

  text = g_string_new ("Debug this Emacs session.\n\n");

  if (error_message != NULL)
    g_string_append_printf (text, "Error: %s\n\n", error_message);

  /* Backtrace.  Its frames print their arguments, which is free text
     from anywhere, so the free-text rules apply to it.  */
  {
    g_autofree gchar *bt = prompt_eval (
      "(progn (require 'cmacs-redact)"
      "  (cmacs-redact-text (with-output-to-string (backtrace))))");
    if (bt != NULL)
      g_string_append_printf (text, "Backtrace:\n%s\n\n", bt);
  }

  /* Recent messages, under the rules of the messages:// resource.  */
  {
    g_autofree gchar *msgs = prompt_eval (
      "(progn (require 'cmacs-redact)"
      "  (cmacs-redact-resource-guard \"messages\")"
      "  (cmacs-redact-text"
      "   (with-current-buffer \"*Messages*\""
      "    (save-excursion"
      "      (goto-char (point-max))"
      "      (forward-line -30)"
      "      (buffer-substring-no-properties (point) (point-max))))))");
    if (msgs != NULL)
      g_string_append_printf (text, "Recent messages:\n%s\n\n", msgs);
  }

  /* Buffer content if specified */
  if (buffer != NULL)
    {
      g_autofree gchar *buf_info = prompt_buffer (buffer,
        "(format \"Buffer: %s\\nMode: %s\\nFile: %s\\n\\n%s\""
        "  (buffer-name)"
        "  (symbol-name major-mode)"
        "  (or (buffer-file-name) \"(no file)\")"
        "  (buffer-substring-no-properties (point-min)"
        "    (min (point-max) (+ (point-min) 10000))))");
      if (buf_info != NULL)
        g_string_append_printf (text, "%s\n\n", buf_info);
    }

  /* Process status */
  {
    g_autofree gchar *status = prompt_eval (
      "(format \"PID: %d, Uptime: %s, Version: %s\""
      "  (emacs-pid) (emacs-uptime) emacs-version)");
    if (status != NULL)
      g_string_append_printf (text, "Process: %s\n", status);
  }

  result = mcp_prompt_result_new (
    "Debug session context for the running Emacs instance");
  msg = mcp_prompt_message_new (MCP_ROLE_USER);
  mcp_prompt_message_add_text (msg, text->str);
  mcp_prompt_result_add_message (result, msg);

  g_string_free (text, TRUE);
  mcp_prompt_message_unref (msg);

  return result;
}

/* ── code_review ──────────────────────────────────────────────────── */

static McpPromptResult *
handle_code_review (McpServer  *server,
                    const gchar *name,
                    GHashTable  *arguments,
                    gpointer     user_data)
{
  const gchar *buffer;
  GString *text;
  McpPromptResult *result;
  McpPromptMessage *msg;

  (void) server;
  (void) name;
  (void) user_data;

  buffer = arguments
    ? g_hash_table_lookup (arguments, "buffer")
    : NULL;

  text = g_string_new ("Review the following code.\n\n");

  {
    g_autofree gchar *content = prompt_buffer (buffer,
      "(format \"File: %s\\nMode: %s\\nSize: %d bytes\\n\\n%s\""
      "  (or (buffer-file-name) (buffer-name))"
      "  (symbol-name major-mode)"
      "  (buffer-size)"
      "  (buffer-substring-no-properties (point-min) (point-max)))");
    if (content != NULL)
      g_string_append (text, content);
    else
      g_string_append (text, "(could not read buffer)");
  }

  result = mcp_prompt_result_new (
    "Code review context for an Emacs buffer");
  msg = mcp_prompt_message_new (MCP_ROLE_USER);
  mcp_prompt_message_add_text (msg, text->str);
  mcp_prompt_result_add_message (result, msg);

  g_string_free (text, TRUE);
  mcp_prompt_message_unref (msg);

  return result;
}

#ifdef HAVE_CMACS_GOWL
/* ── gowl_layout ──────────────────────────────────────────────────── */

static McpPromptResult *
handle_gowl_layout (McpServer  *server,
                    const gchar *name,
                    GHashTable  *arguments,
                    gpointer     user_data)
{
  GString *text;
  McpPromptResult *result;
  McpPromptMessage *msg;

  (void) server;
  (void) name;
  (void) arguments;
  (void) user_data;

  text = g_string_new (
    "Current gowl Wayland compositor state.\n\n");

  {
    g_autofree gchar *layout = prompt_eval (
      "(prin1-to-string (gowl-get-layout))");
    if (layout != NULL)
      g_string_append_printf (text, "Layout: %s\n\n", layout);
  }

  {
    /* CMACS redact: the tool of the same name, not the raw list, so a
       window the rules hide is not named here either.  */
    g_autofree gchar *clients = prompt_eval (
      "(progn (require 'cmacs-gowl-tools)"
      "  (cmacs-brigade-call-tool \"gowl_list_clients\" nil))");
    if (clients != NULL && !g_str_has_prefix (clients, "Error: "))
      g_string_append_printf (text, "Clients:\n%s\n\n", clients);
  }

  {
    g_autofree gchar *monitors = cmacs_dispatch_gowl_list_monitors (NULL);
    if (monitors != NULL)
      g_string_append_printf (text, "Monitors:\n%s\n\n", monitors);
  }

  {
    g_autofree gchar *workspaces = prompt_eval (
      "(prin1-to-string (gowl-workspace-list))");
    if (workspaces != NULL)
      g_string_append_printf (text, "Workspaces:\n%s\n", workspaces);
  }

  result = mcp_prompt_result_new (
    "Compositor layout context for the running gowl session");
  msg = mcp_prompt_message_new (MCP_ROLE_USER);
  mcp_prompt_message_add_text (msg, text->str);
  mcp_prompt_result_add_message (result, msg);

  g_string_free (text, TRUE);
  mcp_prompt_message_unref (msg);

  return result;
}
#endif /* HAVE_CMACS_GOWL */

#ifdef HAVE_CMACS_PODOMATION
/* ── automation_author ────────────────────────────────────────────── */

static McpPromptResult *
handle_automation_author (McpServer  *server,
                          const gchar *name,
                          GHashTable  *arguments,
                          gpointer     user_data)
{
  GString *text;
  McpPromptResult *result;
  McpPromptMessage *msg;

  (void) server;
  (void) name;
  (void) arguments;
  (void) user_data;

  text = g_string_new (
    "Author a podomation automation. The podomation engine reacts to "
    "events with pods written in its DSL.\n\n");

  {
    g_autofree gchar *modules = prompt_eval (
      "(prin1-to-string (cmacs-podomation-list-modules))");
    if (modules != NULL)
      g_string_append_printf (text, "Loaded modules:\n%s\n\n", modules);
  }

  {
    g_autofree gchar *pods = prompt_eval (
      "(prin1-to-string (cmacs-podomation-list-pods))");
    if (pods != NULL)
      g_string_append_printf (text, "Active pods:\n%s\n\n", pods);
  }

  {
    g_autofree gchar *running = prompt_eval (
      "(if (cmacs-podomation-running-p) \"running\" \"stopped\")");
    if (running != NULL)
      g_string_append_printf (text, "Engine: %s\n", running);
  }

  result = mcp_prompt_result_new (
    "Authoring context for the podomation automation engine");
  msg = mcp_prompt_message_new (MCP_ROLE_USER);
  mcp_prompt_message_add_text (msg, text->str);
  mcp_prompt_result_add_message (result, msg);

  g_string_free (text, TRUE);
  mcp_prompt_message_unref (msg);

  return result;
}
#endif /* HAVE_CMACS_PODOMATION */

/* ── Registration ─────────────────────────────────────────────────── */

void
cmacs_mcp_register_prompts (McpServer *server)
{
  McpPrompt *prompt;

  /* debug_session */
  prompt = mcp_prompt_new ("debug_session",
    "Start a debug session with full Emacs context: backtrace, "
    "messages, buffer content, and process info.");
  mcp_prompt_add_argument_full (prompt, "error_message",
    "Error message or symptom to investigate", FALSE);
  mcp_prompt_add_argument_full (prompt, "buffer",
    "Buffer name to include in context", FALSE);
  mcp_server_add_prompt (server, prompt,
    handle_debug_session, NULL, NULL);
  g_object_unref (prompt);

  /* code_review */
  prompt = mcp_prompt_new ("code_review",
    "Review code in an Emacs buffer with file info and content.");
  mcp_prompt_add_argument_full (prompt, "buffer",
    "Buffer name to review (defaults to current buffer)", FALSE);
  mcp_server_add_prompt (server, prompt,
    handle_code_review, NULL, NULL);
  g_object_unref (prompt);

#ifdef HAVE_CMACS_GOWL
  /* gowl_layout */
  prompt = mcp_prompt_new ("gowl_layout",
    "Compositor state context: current layout, clients, monitors, "
    "and workspaces.");
  mcp_server_add_prompt (server, prompt,
    handle_gowl_layout, NULL, NULL);
  g_object_unref (prompt);
#endif

#ifdef HAVE_CMACS_PODOMATION
  /* automation_author */
  prompt = mcp_prompt_new ("automation_author",
    "Authoring context for podomation: loaded modules, active pods, "
    "and engine status.");
  mcp_server_add_prompt (server, prompt,
    handle_automation_author, NULL, NULL);
  g_object_unref (prompt);
#endif
}

#endif /* HAVE_CMACS_MCP */
