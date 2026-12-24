/* cmacs-ai-media.c --- media job services, and the gate before they charge

Copyright (C) 2026 Zach Podbielniak

This file is part of CMacs.

CMacs is free software: you can redistribute it and/or modify it under
the terms of the GNU Affero General Public License as published by the
Free Software Foundation, either version 3 of the License, or (at your
option) any later version.

CMacs is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public License for
more details.

You should have received a copy of the GNU Affero General Public License
along with CMacs.  If not, see <https://www.gnu.org/licenses/>.

SPDX-License-Identifier: AGPL-3.0-or-later

   ai-glib's AiMediaGenerator services: Higgsfield (images, video),
   ComfyUI (your own server), Meshy (3D), PixelLab (pixel art) and ACE-Step
   (music, on your own acestep.cpp ace-server).  They
   are job queues -- submit returns an id at once, the work happens
   elsewhere, and the results are URLs that expire -- so everything here
   is one request and one callback.  Nothing waits: waiting is a Lisp
   timer's work (lisp/cmacs/cmacs-ai-media.el).

   Three of the five cost money, and one of them is not asked for a price
   in advance.  ComfyUI and ACE-Step are servers the user runs: they go
   through the same submit, which asks them for no token.  So SUBMIT IS GATED, and gated here rather than in Lisp:
   the DEFUN that submits refuses a service that charges unless it is
   handed a one-time token, and the only DEFUN that makes one
   (`cmacs-ai-media--approve') asks the person, in words built here from
   the request itself, and refuses to ask when nobody is there to answer:
   in batch, in a tool call or any RPC (`inhibit-interaction'), in a
   keyboard macro, and outside the approval command.  A token is for
   exactly one request -- the hash covers the service, where it is, the
   model, the prompt and every parameter -- is spent by the submit that
   uses it, and expires.

   That stops accidents and every tool.  It is not a sandbox: an agent
   given `eval' runs as the user and can redefine `yes-or-no-p'.  The
   manual says so.

   Credentials go into the client object and are not readable back out of
   it.  They reach here as arguments of `cmacs-ai-media--client' and are
   in no message, log or file of ours.  */

#include <config.h>

#ifdef HAVE_CMACS_AI

#include "lisp.h"
#include "coding.h"
#include "keyboard.h"
#include "window.h"
#include "cmacs-ai.h"
#include "cmacs-glib-loop.h"
#include "cmacs-eval-dispatch.h"

#include <ai-glib.h>
#include <glib.h>
#include <string.h>
#include <sys/stat.h>

/* ── Clients ────────────────────────────────────────────────────── */

typedef enum
{
  SERVICE_HIGGSFIELD,
  SERVICE_COMFYUI,
  SERVICE_MESHY,
  SERVICE_PIXELLAB,
  SERVICE_ACESTEP
} Service;

typedef struct
{
  Service           service;
  AiMediaGenerator *gen;
} Client;

static GHashTable *media_clients;       /* guint -> Client* */
static guint       media_next_client = 1;

static void
client_free (gpointer data)
{
  Client *c = data;

  g_clear_object (&c->gen);
  g_free (c);
}

static const gchar *
service_name (Service s)
{
  switch (s)
    {
    case SERVICE_HIGGSFIELD: return "higgsfield";
    case SERVICE_COMFYUI:    return "comfyui";
    case SERVICE_MESHY:      return "meshy";
    case SERVICE_PIXELLAB:   return "pixellab";
    case SERVICE_ACESTEP:    return "acestep";
    }
  return "?";
}

/* Whether a job of this service can cost money.  ComfyUI and ACE-Step
   are servers the user runs (ai-glib estimates both at 0, "no charge",
   not "unknown"); everything else charges, or might.  */
static gboolean
service_charges (Service s)
{
  return s != SERVICE_COMFYUI && s != SERVICE_ACESTEP;
}

static const gchar *
client_base_url (Client *c)
{
  switch (c->service)
    {
    case SERVICE_HIGGSFIELD:
      return ai_higgsfield_client_get_base_url (AI_HIGGSFIELD_CLIENT (c->gen));
    case SERVICE_COMFYUI:
      return ai_comfyui_client_get_base_url (AI_COMFYUI_CLIENT (c->gen));
    case SERVICE_MESHY:
      return ai_meshy_client_get_base_url (AI_MESHY_CLIENT (c->gen));
    case SERVICE_PIXELLAB:
      return ai_pixellab_client_get_base_url (AI_PIXELLAB_CLIENT (c->gen));
    case SERVICE_ACESTEP:
      return ai_acestep_client_get_base_url (AI_ACESTEP_CLIENT (c->gen));
    }
  return "";
}

static Client *
client_get (Lisp_Object handle)
{
  Client *c;

  CHECK_FIXNAT (handle);
  c = media_clients != NULL
    ? g_hash_table_lookup (media_clients,
                           GUINT_TO_POINTER ((guint) XFIXNAT (handle)))
    : NULL;
  if (c == NULL)
    error ("cmacs-ai-media: no such client");
  return c;
}

/* A string member of PLIST, or NULL.  The result points into the Lisp
   string: use it before anything can collect.  */
static const gchar *
plist_string (Lisp_Object plist, const char *key)
{
  Lisp_Object v = plist_get (plist, intern (key));

  if (NILP (v))
    return NULL;
  CHECK_STRING (v);
  return SSDATA (v);
}

DEFUN ("cmacs-ai-media--client", Fcmacs_ai_media__client,
       Scmacs_ai_media__client, 1, 2, 0,
       doc: /* Make a client of the media SERVICE; return its handle.
SERVICE is `higgsfield', `comfyui', `meshy', `pixellab' or `acestep'.
OPTIONS is a plist: :url (another base URL), :key and :secret
\(Higgsfield's two parts), :key alone (Meshy, PixelLab; the bearer token
of a proxy in front of ComfyUI or ace-server), :workflow (ComfyUI's
API-format JSON) and :timeout in seconds (ACE-Step: the deadline of each
job, 0 for none).  The key cannot be read back.  */)
  (Lisp_Object service, Lisp_Object options)
{
  Client *c;
  const gchar *url, *key, *secret, *workflow;
  Lisp_Object timeout = plist_get (options, QCtimeout);
  guint seconds = 0;
  g_autoptr (GError) err = NULL;
  gboolean ok = TRUE;

  CHECK_SYMBOL (service);
  url = plist_string (options, ":url");
  key = plist_string (options, ":key");
  secret = plist_string (options, ":secret");
  workflow = plist_string (options, ":workflow");
  if (!NILP (timeout))
    {
      CHECK_FIXNAT (timeout);
      seconds = (guint) min (XFIXNAT (timeout), 3600);
    }

  c = g_new0 (Client, 1);
  if (EQ (service, intern ("higgsfield")))
    {
      AiHiggsfieldClient *h = ai_higgsfield_client_new ();

      c->service = SERVICE_HIGGSFIELD;
      c->gen = AI_MEDIA_GENERATOR (h);
      if (key != NULL && secret != NULL)
        ai_higgsfield_client_set_credentials (h, key, secret);
      if (url != NULL)
        ai_higgsfield_client_set_base_url (h, url);
      if (seconds > 0)
        ai_higgsfield_client_set_timeout (h, seconds);
    }
  else if (EQ (service, intern ("comfyui")))
    {
      AiComfyuiClient *f = ai_comfyui_client_new (url);

      c->service = SERVICE_COMFYUI;
      c->gen = AI_MEDIA_GENERATOR (f);
      if (key != NULL)
        ai_comfyui_client_set_token (f, key);
      if (workflow != NULL)
        ok = ai_comfyui_client_set_workflow (f, workflow, &err);
      if (seconds > 0)
        ai_comfyui_client_set_timeout (f, seconds);
    }
  else if (EQ (service, intern ("meshy")))
    {
      AiMeshyClient *m = ai_meshy_client_new ();

      c->service = SERVICE_MESHY;
      c->gen = AI_MEDIA_GENERATOR (m);
      if (key != NULL)
        ai_meshy_client_set_api_key (m, key);
      if (url != NULL)
        ai_meshy_client_set_base_url (m, url);
      if (seconds > 0)
        ai_meshy_client_set_timeout (m, seconds);
    }
  else if (EQ (service, intern ("pixellab")))
    {
      AiPixellabClient *p = ai_pixellab_client_new ();

      c->service = SERVICE_PIXELLAB;
      c->gen = AI_MEDIA_GENERATOR (p);
      if (key != NULL)
        ai_pixellab_client_set_api_key (p, key);
      if (url != NULL)
        ai_pixellab_client_set_base_url (p, url);
      if (seconds > 0)
        ai_pixellab_client_set_timeout (p, seconds);
    }
  else if (EQ (service, intern ("acestep")))
    {
      AiAcestepClient *a = url != NULL ? ai_acestep_client_new_with_url (url)
                                       : ai_acestep_client_new ();

      c->service = SERVICE_ACESTEP;
      c->gen = AI_MEDIA_GENERATOR (a);
      if (key != NULL)
        ai_acestep_client_set_api_key (a, key);
      if (!NILP (timeout))
        ai_acestep_client_set_timeout_seconds (a, seconds);
    }
  else
    {
      g_free (c);
      error ("cmacs-ai-media: there is no such service");
    }
  if (!ok)
    {
      Lisp_Object msg = build_string (err != NULL ? err->message
                                                  : "bad workflow");
      client_free (c);
      xsignal2 (Qerror, build_string ("cmacs-ai-media"), msg);
    }
  if (media_clients == NULL)
    media_clients = g_hash_table_new_full (g_direct_hash, g_direct_equal,
                                           NULL, client_free);
  g_hash_table_insert (media_clients, GUINT_TO_POINTER (media_next_client), c);
  return make_uint (media_next_client++);
}

DEFUN ("cmacs-ai-media--client-free", Fcmacs_ai_media__client_free,
       Scmacs_ai_media__client_free, 1, 1, 0,
       doc: /* Forget media client HANDLE.  Requests in flight still answer.  */)
  (Lisp_Object handle)
{
  CHECK_FIXNAT (handle);
  if (media_clients != NULL)
    g_hash_table_remove (media_clients,
                         GUINT_TO_POINTER ((guint) XFIXNAT (handle)));
  return Qnil;
}

DEFUN ("cmacs-ai-media--abilities", Fcmacs_ai_media__abilities,
       Scmacs_ai_media__abilities, 1, 1, 0,
       doc: /* What media client HANDLE's service can do, as a list of symbols.
`charges', `estimate', `cancel', `upload', `balance', `probe'.  */)
  (Lisp_Object handle)
{
  Client *c = client_get (handle);
  Lisp_Object out = Qnil;

  if (c->service == SERVICE_ACESTEP)
    out = Fcons (intern ("probe"), out);
  if (c->service == SERVICE_MESHY || c->service == SERVICE_PIXELLAB)
    out = Fcons (intern ("balance"), out);
  if (c->service == SERVICE_HIGGSFIELD || c->service == SERVICE_COMFYUI)
    out = Fcons (intern ("upload"), out);
  if (ai_media_generator_can_cancel (c->gen))
    out = Fcons (intern ("cancel"), out);
  if (ai_media_generator_can_estimate (c->gen))
    out = Fcons (intern ("estimate"), out);
  if (service_charges (c->service))
    out = Fcons (intern ("charges"), out);
  return out;
}

/* ── Requests ───────────────────────────────────────────────────── */

/* Build the request MODEL, PROMPT and PARAMS_JSON (an object) describe.  */
static AiMediaRequest *
request_new (const gchar *model, const gchar *prompt,
             const gchar *params_json, GError **err)
{
  AiMediaRequest *req = ai_media_request_new (model, prompt);
  g_autoptr (JsonParser) parser = NULL;
  JsonObjectIter iter;
  const gchar *name;
  JsonNode *value;

  if (params_json == NULL || *params_json == '\0')
    return req;
  parser = json_parser_new ();
  if (!json_parser_load_from_data (parser, params_json, -1, err))
    {
      g_object_unref (req);
      return NULL;
    }
  if (json_parser_get_root (parser) == NULL
      || !JSON_NODE_HOLDS_OBJECT (json_parser_get_root (parser)))
    {
      g_set_error (err, G_IO_ERROR, G_IO_ERROR_INVALID_ARGUMENT,
                   "a request's parameters are a JSON object");
      g_object_unref (req);
      return NULL;
    }
  json_object_iter_init (&iter, json_node_get_object
                                  (json_parser_get_root (parser)));
  while (json_object_iter_next (&iter, &name, &value))
    ai_media_request_set_param_json (req, name, value);
  return req;
}

static void
hash_part (GChecksum *sum, const gchar *part)
{
  const gchar *s = part != NULL ? part : "";
  gchar length[32];

  /* The length first, so that no two requests run together alike.  */
  g_snprintf (length, sizeof length, "%" G_GSIZE_FORMAT ":", strlen (s));
  g_checksum_update (sum, (const guchar *) length, -1);
  g_checksum_update (sum, (const guchar *) s, -1);
}

/* A request's three strings from Lisp, copied.  */
typedef struct
{
  gchar *model, *prompt, *params;
} RequestArgs;

static void
request_args_clear (RequestArgs *a)
{
  g_free (a->model);
  g_free (a->prompt);
  g_free (a->params);
}

static void
request_args (Lisp_Object model, Lisp_Object prompt, Lisp_Object params,
              RequestArgs *out)
{
  if (!NILP (model))
    CHECK_STRING (model);
  if (!NILP (prompt))
    CHECK_STRING (prompt);
  if (!NILP (params))
    CHECK_STRING (params);
  out->model = NILP (model) ? NULL : g_strdup (SSDATA (ENCODE_UTF_8 (model)));
  out->prompt = NILP (prompt) ? NULL
    : g_strdup (SSDATA (ENCODE_UTF_8 (prompt)));
  out->params = NILP (params) ? NULL
    : g_strdup (SSDATA (ENCODE_UTF_8 (params)));
}

/* Whether MODEL is a plain name: it goes into the question, so it may not
   bring words of its own there.  */
static gboolean
model_is_plain (const gchar *model)
{
  const gchar *p;

  if (model == NULL || *model == '\0' || strlen (model) > 128)
    return FALSE;
  for (p = model; *p != '\0'; p++)
    if (!g_ascii_isalnum (*p) && strchr ("._/-", *p) == NULL)
      return FALSE;
  return TRUE;
}

/* Refuse a request whose parameters say something else than its model
   and its prompt do: those are what a person is shown.  `operation'
   replaces the model in Meshy and PixelLab, and PixelLab's description
   fields replace the prompt.  */
static void
check_shown_is_sent (Client *c, RequestArgs *a)
{
  static const gchar *const overrides[] = {
    "operation", "prompt", "description", "action_description"
  };
  g_autoptr (AiMediaRequest) req = NULL;
  g_autoptr (GError) err = NULL;
  const gchar *problem = NULL;
  guint i;

  if (!service_charges (c->service))
    return;
  req = request_new (a->model, a->prompt, a->params, &err);
  if (req == NULL)
    problem = "its parameters are not a JSON object";
  else if (!model_is_plain (a->model))
    problem = "its model is not a plain name";
  for (i = 0; problem == NULL && i < G_N_ELEMENTS (overrides); i++)
    if (ai_media_request_has_param (req, overrides[i]))
      problem = overrides[i];
  if (problem != NULL)
    {
      Lisp_Object text = build_string (problem);

      request_args_clear (a);
      xsignal2 (Qerror, build_string ("cmacs-ai-media: a parameter may not \
say what the model and the prompt say"), text);
    }
}

/* S as one line of at most MOST characters, with no control characters:
   the question is read by a person.  */
static gchar *
one_line (const gchar *s, guint most)
{
  GString *out = g_string_new (NULL);
  g_autofree gchar *valid = g_utf8_make_valid (s != NULL ? s : "", -1);
  const gchar *p;
  guint n = 0;

  for (p = valid; *p != '\0' && n < most; p = g_utf8_next_char (p), n++)
    {
      gunichar ch = g_utf8_get_char (p);

      g_string_append_unichar (out, g_unichar_isprint (ch) ? ch : ' ');
    }
  if (*p != '\0')
    g_string_append (out, "...");
  return g_string_free (out, FALSE);
}

/* The parameters of A as the question shows them: pictures are named and
   not shown.  */
static gchar *
shown_params (RequestArgs *a)
{
  g_autoptr (JsonParser) parser = NULL;
  JsonObjectIter iter;
  const gchar *name;
  JsonNode *value;
  GString *out;
  g_autofree gchar *all = NULL;

  if (a->params == NULL || *a->params == '\0')
    return g_strdup ("");
  parser = json_parser_new ();
  if (!json_parser_load_from_data (parser, a->params, -1, NULL)
      || json_parser_get_root (parser) == NULL
      || !JSON_NODE_HOLDS_OBJECT (json_parser_get_root (parser)))
    return g_strdup ("");
  out = g_string_new (NULL);
  json_object_iter_init (&iter, json_node_get_object
                                  (json_parser_get_root (parser)));
  while (json_object_iter_next (&iter, &name, &value))
    {
      g_autofree gchar *text = json_to_string (value, FALSE);

      g_string_append_printf (out, "%s%s: %s", out->len > 0 ? ", " : "", name,
                              strlen (text) > 80 ? "(a picture)" : text);
    }
  all = g_string_free (out, FALSE);
  return one_line (all, 200);
}

/* What identifies exactly this request to exactly this service.  */
static gchar *
request_hash (Client *c, const gchar *model, const gchar *prompt,
              const gchar *params_json)
{
  GChecksum *sum = g_checksum_new (G_CHECKSUM_SHA256);
  gchar *out;

  hash_part (sum, service_name (c->service));
  hash_part (sum, client_base_url (c));
  hash_part (sum, model);
  hash_part (sum, prompt);
  hash_part (sum, params_json);
  out = g_strdup (g_checksum_get_string (sum));
  g_checksum_free (sum);
  return out;
}

DEFUN ("cmacs-ai-media--request-hash", Fcmacs_ai_media__request_hash,
       Scmacs_ai_media__request_hash, 4, 4, 0,
       doc: /* What identifies the request MODEL, PROMPT, PARAMS to HANDLE.
Approval is of this.  */)
  (Lisp_Object handle, Lisp_Object model, Lisp_Object prompt,
   Lisp_Object params)
{
  Client *c = client_get (handle);
  RequestArgs a;
  g_autofree gchar *hash = NULL;

  request_args (model, prompt, params, &a);
  hash = request_hash (c, a.model, a.prompt, a.params);
  request_args_clear (&a);
  return build_string (hash);
}

/* ── Approval ───────────────────────────────────────────────────── */

#define APPROVAL_SECONDS 120

typedef struct
{
  gchar *hash;
  gint64 expires;
} Approval;

static GHashTable *approvals;           /* token -> Approval* */

static void
approval_free (gpointer data)
{
  Approval *a = data;

  g_free (a->hash);
  g_free (a);
}

DEFUN ("cmacs-ai-media--approve", Fcmacs_ai_media__approve,
       Scmacs_ai_media__approve, 5, 5, 0,
       doc: /* Ask the person to approve one paid job; return a token, or nil.
The request is MODEL, PROMPT and PARAMS for media client HANDLE.  PRICE
is what is known of its price, as a string.

The question is put in words made from the request itself.  Signals an
error instead of asking when there is nobody to ask: in batch, in a tool
call or anything else that binds `inhibit-interaction', in a keyboard
macro, or outside `cmacs-ai-media-approve'.  Code run by an RPC, a GLib
callback, a timer, a Lisp thread,
a process filter or a hook is refused whatever it binds.  The
token submits exactly this request, once, within two minutes.  */)
  (Lisp_Object handle, Lisp_Object model, Lisp_Object prompt,
   Lisp_Object params, Lisp_Object price)
{
  Client *c = client_get (handle);
  RequestArgs a;
  g_autofree gchar *hash = NULL;
  g_autofree gchar *token = NULL;
  g_autofree gchar *shown = NULL;
  g_autofree gchar *with = NULL;
  g_autofree gchar *question = NULL;
  Lisp_Object text;
  Approval *approval;

  CHECK_STRING (price);
  if (cmacs_dispatch_asked_from_aside_p ())
    error ("A paid job is never approved over RPC, for an agent, from a "
           "timer or from a thread; use M-x cmacs-ai-media-approve");
  if (noninteractive || inhibit_interaction
      || !NILP (Vexecuting_kbd_macro)
      || !EQ (Vthis_command, Qcmacs_ai_media_approve))
    error ("A paid job is approved by a person, with "
           "M-x cmacs-ai-media-approve");

  request_args (model, prompt, params, &a);
  check_shown_is_sent (c, &a);
  hash = request_hash (c, a.model, a.prompt, a.params);
  /* Enough of the prompt to know it by; the job buffer has all of it.  */
  shown = one_line (a.prompt, 60);
  with = shown_params (&a);
  question = g_strdup_printf ("Spend %s at %s on %s: \"%s\"%s%s%s? ",
                              SSDATA (price), service_name (c->service),
                              a.model, shown, *with != '\0' ? " {" : "",
                              with, *with != '\0' ? "}" : "");
  request_args_clear (&a);

  text = build_string (question);
  if (NILP (calln (intern ("yes-or-no-p"), text)))
    return Qnil;

  token = g_uuid_string_random ();
  approval = g_new0 (Approval, 1);
  approval->hash = g_steal_pointer (&hash);
  approval->expires = g_get_monotonic_time ()
    + (gint64) APPROVAL_SECONDS * G_USEC_PER_SEC;
  if (approvals == NULL)
    approvals = g_hash_table_new_full (g_str_hash, g_str_equal, g_free,
                                       approval_free);
  g_hash_table_insert (approvals, g_strdup (token), approval);
  return build_string (token);
}

/* Spend TOKEN on the request HASH.  Whatever comes of it, TOKEN is gone.  */
static gboolean
approval_spend (const gchar *token, const gchar *hash)
{
  Approval *a;
  gboolean ok;

  if (token == NULL || approvals == NULL)
    return FALSE;
  a = g_hash_table_lookup (approvals, token);
  if (a == NULL)
    return FALSE;
  ok = strcmp (a->hash, hash) == 0
    && g_get_monotonic_time () < a->expires;
  g_hash_table_remove (approvals, token);
  return ok;
}

/* ── Answers ────────────────────────────────────────────────────── */

typedef struct
{
  uint64_t  cookie;
  Service   service;
  gchar    *path;               /* download: where it goes */
  gint64    credits;            /* estimate: Meshy's, or -1 */
} Call;

static Call *
call_new (Client *c, Lisp_Object callback)
{
  Call *call;

  if (NILP (Ffunctionp (callback)))
    wrong_type_argument (Qfunctionp, callback);
  call = g_new0 (Call, 1);
  call->cookie = cmacs_dispatch_callback_register (callback);
  call->service = c->service;
  call->credits = -1;
  return call;
}

static void
call_answer (Call *call, Lisp_Object payload)
{
  cmacs_dispatch_callback_invoke1 (call->cookie, payload);
  g_free (call->path);
  g_free (call);
}

/* Answer with ERR: (:error MESSAGE :code SYMBOL).  */
static void
call_fail (Call *call, GError *err)
{
  const gchar *nick = "unknown";
  Lisp_Object payload;

  if (err != NULL && err->domain == AI_ERROR)
    {
      GEnumClass *klass = g_type_class_ref (AI_TYPE_ERROR);
      GEnumValue *value = g_enum_get_value (klass, err->code);

      if (value != NULL)
        nick = value->value_nick;
      payload = list4 (QCerror, build_string (err->message),
                       intern (":code"), intern (nick));
      g_type_class_unref (klass);
    }
  else
    payload = list4 (QCerror, build_string (err != NULL ? err->message
                                                        : "unknown error"),
                     intern (":code"), intern (nick));
  g_clear_error (&err);
  call_answer (call, payload);
}

static Lisp_Object
opt_string (const gchar *s)
{
  return s != NULL ? build_string (s) : Qnil;
}

static Lisp_Object
opt_int (gint64 n)
{
  return n >= 0 ? make_int (n) : Qnil;
}

/* ── Submit ─────────────────────────────────────────────────────── */

static void
on_submitted (GObject *src, GAsyncResult *res, gpointer user)
{
  Call *call = user;
  GError *err = NULL;
  g_autofree gchar *id = ai_media_generator_submit_finish
                           (AI_MEDIA_GENERATOR (src), res, &err);

  if (id == NULL)
    call_fail (call, err);
  else
    call_answer (call, list2 (intern (":id"), build_string (id)));
}

DEFUN ("cmacs-ai-media--submit", Fcmacs_ai_media__submit,
       Scmacs_ai_media__submit, 6, 6, 0,
       doc: /* Submit the job MODEL, PROMPT, PARAMS to media client HANDLE.
A service that charges takes only a job that has been approved: TOKEN is
what `cmacs-ai-media--approve' returned for exactly this request, and is
spent by this call.  CALLBACK gets (:id ID) or (:error MESSAGE :code
SYMBOL).  */)
  (Lisp_Object handle, Lisp_Object model, Lisp_Object prompt,
   Lisp_Object params, Lisp_Object token, Lisp_Object callback)
{
  Client *c = client_get (handle);
  RequestArgs a;
  g_autofree gchar *hash = NULL;
  g_autoptr (AiMediaRequest) req = NULL;
  g_autoptr (GError) err = NULL;
  Lisp_Object msg;

  if (!NILP (token))
    CHECK_STRING (token);
  if (NILP (Ffunctionp (callback)))
    wrong_type_argument (Qfunctionp, callback);
  request_args (model, prompt, params, &a);
  check_shown_is_sent (c, &a);
  hash = request_hash (c, a.model, a.prompt, a.params);
  if (service_charges (c->service)
      && !approval_spend (NILP (token) ? NULL : SSDATA (token), hash))
    {
      request_args_clear (&a);
      error ("This job costs money and has not been approved");
    }
  req = request_new (a.model, a.prompt, a.params, &err);
  request_args_clear (&a);
  if (req == NULL)
    {
      msg = build_string (err != NULL ? err->message : "bad request");
      xsignal2 (Qerror, build_string ("cmacs-ai-media"), msg);
    }
  ai_media_generator_submit_async (c->gen, req, NULL, on_submitted,
                                   call_new (c, callback));
  return Qnil;
}

/* ── Estimate ───────────────────────────────────────────────────── */

static void
on_estimated (GObject *src, GAsyncResult *res, gpointer user)
{
  Call *call = user;
  GError *err = NULL;
  gint64 micro = AI_MEDIA_COST_UNKNOWN;

  if (!ai_media_generator_estimate_finish (AI_MEDIA_GENERATOR (src), res,
                                           &micro, &err))
    call_fail (call, err);
  else
    call_answer (call, list4 (intern (":micro-usd"), opt_int (micro),
                              intern (":credits"), opt_int (call->credits)));
}

DEFUN ("cmacs-ai-media--estimate", Fcmacs_ai_media__estimate,
       Scmacs_ai_media__estimate, 5, 5, 0,
       doc: /* Ask what the job MODEL, PROMPT, PARAMS would cost at HANDLE.
Nothing is queued or charged.  CALLBACK gets (:micro-usd N :credits N),
either nil when the service does not say -- which is not zero -- or
\(:error MESSAGE :code SYMBOL).  */)
  (Lisp_Object handle, Lisp_Object model, Lisp_Object prompt,
   Lisp_Object params, Lisp_Object callback)
{
  Client *c = client_get (handle);
  RequestArgs a;
  g_autoptr (AiMediaRequest) req = NULL;
  g_autoptr (GError) err = NULL;
  Call *call = call_new (c, callback);

  request_args (model, prompt, params, &a);
  req = request_new (a.model, a.prompt, a.params, &err);
  if (req == NULL)
    {
      request_args_clear (&a);
      call_fail (call, g_steal_pointer (&err));
      return Qnil;
    }
  if (c->service == SERVICE_MESHY)
    {
      call->credits = ai_meshy_estimate_credits (a.model, req, &err);
      if (call->credits < 0 && err != NULL)
        {
          request_args_clear (&a);
          call_fail (call, g_steal_pointer (&err));
          return Qnil;
        }
      /* The table is local; the interface's estimate adds nothing.  */
      request_args_clear (&a);
      call_answer (call, list4 (intern (":micro-usd"), Qnil,
                                intern (":credits"),
                                opt_int (call->credits)));
      return Qnil;
    }
  request_args_clear (&a);
  if (!ai_media_generator_can_estimate (c->gen))
    {
      call_answer (call, list4 (intern (":micro-usd"), Qnil,
                                intern (":credits"), Qnil));
      return Qnil;
    }
  ai_media_generator_estimate_async (c->gen, req, NULL, on_estimated, call);
  return Qnil;
}

/* ── Poll ───────────────────────────────────────────────────────── */

static Lisp_Object
job_to_lisp (AiMediaJob *job)
{
  const gchar *const *names = ai_media_job_get_result_names (job);
  const gchar *const *urls = ai_media_job_get_result_urls (job);
  Lisp_Object results = Qnil;
  gint i;

  if (names != NULL && names[0] != NULL)
    for (i = (gint) g_strv_length ((gchar **) names) - 1; i >= 0; i--)
      results = Fcons (Fcons (build_string (names[i]),
                              opt_string (ai_media_job_get_result_url
                                            (job, names[i]))),
                       results);
  else if (urls != NULL)
    for (i = (gint) g_strv_length ((gchar **) urls) - 1; i >= 0; i--)
      results = Fcons (Fcons (make_formatted_string ("%d", i + 1),
                              build_string (urls[i])),
                       results);
  return list (intern (":id"), opt_string (ai_media_job_get_id (job)),
               intern (":state"),
               intern (ai_media_job_state_to_string
                         (ai_media_job_get_state (job))),
               intern (":status"),
               opt_string (ai_media_job_get_provider_status (job)),
               intern (":message"),
               opt_string (ai_media_job_get_error_message (job)),
               intern (":results"), results,
               intern (":credits"),
               opt_int (ai_media_job_get_credits (job)),
               intern (":micro-usd"),
               opt_int (ai_media_job_get_cost_micro_usd (job)),
               intern (":expires"),
               opt_string (ai_media_job_get_expires_at (job)));
}

static void
on_polled (GObject *src, GAsyncResult *res, gpointer user)
{
  Call *call = user;
  GError *err = NULL;
  g_autoptr (AiMediaJob) job = ai_media_generator_poll_finish
                                 (AI_MEDIA_GENERATOR (src), res, &err);

  if (job == NULL)
    call_fail (call, err);
  else
    call_answer (call, job_to_lisp (job));
}

DEFUN ("cmacs-ai-media--poll", Fcmacs_ai_media__poll, Scmacs_ai_media__poll,
       3, 3, 0,
       doc: /* Ask media client HANDLE where job ID is.
CALLBACK gets a plist: :id (it can change: keep this one), :state
\(queued, running, done, failed or cancelled), :status, :message, :results
\((NAME . URL) ...), :credits, :micro-usd and :expires; or (:error MESSAGE
:code SYMBOL).  */)
  (Lisp_Object handle, Lisp_Object id, Lisp_Object callback)
{
  Client *c = client_get (handle);

  CHECK_STRING (id);
  ai_media_generator_poll_async (c->gen, SSDATA (id), NULL, on_polled,
                                 call_new (c, callback));
  return Qnil;
}

/* ── Download ───────────────────────────────────────────────────── */

static void
on_downloaded (GObject *src, GAsyncResult *res, gpointer user)
{
  Call *call = user;
  GError *err = NULL;
  g_autoptr (GBytes) bytes = ai_media_generator_download_finish
                               (AI_MEDIA_GENERATOR (src), res, &err);
  gsize size = 0;
  gconstpointer data;

  if (bytes == NULL)
    {
      call_fail (call, err);
      return;
    }
  data = g_bytes_get_data (bytes, &size);
  /* Written whole and renamed into place, readable by the owner only.  */
  if (!g_file_set_contents_full (call->path, data != NULL ? data : "",
                                 (gssize) size, G_FILE_SET_CONTENTS_CONSISTENT,
                                 0600, &err))
    call_fail (call, err);
  else
    call_answer (call, list4 (intern (":file"),
                              DECODE_FILE (build_unibyte_string (call->path)),
                              intern (":bytes"), make_uint (size)));
}

DEFUN ("cmacs-ai-media--download", Fcmacs_ai_media__download,
       Scmacs_ai_media__download, 4, 4, 0,
       doc: /* Have media client HANDLE fetch the result URL into FILE.
CALLBACK gets (:file FILE :bytes N) or (:error MESSAGE :code SYMBOL).  */)
  (Lisp_Object handle, Lisp_Object url, Lisp_Object file,
   Lisp_Object callback)
{
  Client *c = client_get (handle);
  Call *call;
  Lisp_Object path;

  CHECK_STRING (url);
  CHECK_STRING (file);
  path = ENCODE_FILE (Fexpand_file_name (file, Qnil));
  call = call_new (c, callback);
  call->path = g_strdup (SSDATA (path));
  ai_media_generator_download_async (c->gen, SSDATA (url), NULL,
                                     on_downloaded, call);
  return Qnil;
}

/* ── Cancel ─────────────────────────────────────────────────────── */

static void
on_cancelled (GObject *src, GAsyncResult *res, gpointer user)
{
  Call *call = user;
  GError *err = NULL;

  if (!ai_media_generator_cancel_finish (AI_MEDIA_GENERATOR (src), res, &err))
    call_fail (call, err);
  else
    call_answer (call, list2 (intern (":cancelled"), Qt));
}

DEFUN ("cmacs-ai-media--cancel", Fcmacs_ai_media__cancel,
       Scmacs_ai_media__cancel, 3, 3, 0,
       doc: /* Ask media client HANDLE to cancel job ID, if it has not started.
CALLBACK gets (:cancelled t) or (:error MESSAGE :code SYMBOL).  */)
  (Lisp_Object handle, Lisp_Object id, Lisp_Object callback)
{
  Client *c = client_get (handle);

  CHECK_STRING (id);
  ai_media_generator_cancel_async (c->gen, SSDATA (id), NULL, on_cancelled,
                                   call_new (c, callback));
  return Qnil;
}

/* ── Pictures to start from ─────────────────────────────────────── */

static void
on_uploaded (GObject *src, GAsyncResult *res, gpointer user)
{
  Call *call = user;
  GError *err = NULL;
  g_autofree gchar *ref = NULL;

  if (call->service == SERVICE_HIGGSFIELD)
    ref = ai_higgsfield_client_upload_finish (AI_HIGGSFIELD_CLIENT (src), res,
                                              &err);
  else
    ref = ai_comfyui_client_upload_finish (AI_COMFYUI_CLIENT (src), res, &err);
  if (ref == NULL)
    call_fail (call, err);
  else
    {
      g_autoptr (JsonNode) node = json_node_new (JSON_NODE_VALUE);
      g_autofree gchar *json = NULL;

      json_node_set_string (node, ref);
      json = json_to_string (node, FALSE);
      call_answer (call, list2 (intern (":json"), build_string (json)));
    }
}

DEFUN ("cmacs-ai-media--picture", Fcmacs_ai_media__picture,
       Scmacs_ai_media__picture, 4, 4, 0,
       doc: /* Turn the image FILE into what media client HANDLE's requests take.
TYPE is its MIME type.  CALLBACK gets (:json JSON), the value of an image
parameter: a URL or a name after an upload (Higgsfield, ComfyUI), a data
URI (Meshy), or an object (PixelLab); or (:error MESSAGE :code SYMBOL).
Uploading costs nothing, but it does send the file to the service.  */)
  (Lisp_Object handle, Lisp_Object file, Lisp_Object type,
   Lisp_Object callback)
{
  Client *c = client_get (handle);
  g_autofree gchar *path = NULL;
  g_autofree gchar *base = NULL;
  g_autofree gchar *uri = NULL;
  g_autofree gchar *json = NULL;
  gchar *data = NULL;
  gsize size = 0;
  g_autoptr (GBytes) bytes = NULL;
  g_autoptr (JsonNode) node = NULL;
  GError *err = NULL;
  Call *call;
  struct stat st;

  CHECK_STRING (file);
  CHECK_STRING (type);
  path = g_strdup (SSDATA (ENCODE_FILE (Fexpand_file_name (file, Qnil))));
  call = call_new (c, callback);
  /* A device never ends and a pipe never answers, and this thread is the
     desktop's.  */
  if (stat (path, &st) != 0 || !S_ISREG (st.st_mode)
      || st.st_size > AI_MESHY_MAX_IMAGE_BYTES)
    {
      call_fail (call, g_error_new (G_IO_ERROR, G_IO_ERROR_INVALID_ARGUMENT,
                                    "not a picture of at most 20 MB"));
      return Qnil;
    }
  if (c->service == SERVICE_MESHY)
    {
      uri = ai_meshy_image_data_uri (path, &err);
      if (uri == NULL)
        call_fail (call, err);
      else
        {
          json = g_strconcat ("\"", uri, "\"", NULL);
          call_answer (call, list2 (intern (":json"), build_string (json)));
        }
      return Qnil;
    }
  if (!g_file_get_contents (path, &data, &size, &err))
    {
      call_fail (call, err);
      return Qnil;
    }
  bytes = g_bytes_new_take (data, size);
  switch (c->service)
    {
    case SERVICE_HIGGSFIELD:
      ai_higgsfield_client_upload_async (AI_HIGGSFIELD_CLIENT (c->gen), bytes,
                                         SSDATA (type), NULL, on_uploaded,
                                         call);
      break;
    case SERVICE_COMFYUI:
      base = g_path_get_basename (path);
      ai_comfyui_client_upload_async (AI_COMFYUI_CLIENT (c->gen), bytes, base,
                                      NULL, on_uploaded, call);
      break;
    case SERVICE_PIXELLAB:
      node = ai_pixellab_image_node_new (bytes, &err);
      if (node == NULL)
        call_fail (call, err);
      else
        {
          json = json_to_string (node, FALSE);
          call_answer (call, list2 (intern (":json"), build_string (json)));
        }
      break;
    case SERVICE_ACESTEP:
      call_fail (call, g_error_new (G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED,
                                    "acestep takes no pictures"));
      break;
    case SERVICE_MESHY:
      break;
    }
  return Qnil;
}

/* ── Balance ────────────────────────────────────────────────────── */

static void
on_balance (GObject *src, GAsyncResult *res, gpointer user)
{
  Call *call = user;
  GError *err = NULL;

  if (call->service == SERVICE_MESHY)
    {
      gint64 balance = -1;

      if (!ai_meshy_client_balance_finish (AI_MESHY_CLIENT (src), res,
                                           &balance, NULL, NULL, &err))
        call_fail (call, err);
      else
        call_answer (call, list2 (intern (":credits"), opt_int (balance)));
    }
  else
    {
      gint64 micro = -1;
      gdouble generations = -1;
      g_autofree gchar *status = NULL;

      if (!ai_pixellab_client_balance_finish (AI_PIXELLAB_CLIENT (src), res,
                                              &micro, &generations, NULL,
                                              &status, &err))
        call_fail (call, err);
      else
        call_answer (call, list (intern (":micro-usd"), opt_int (micro),
                                 intern (":generations"),
                                 generations >= 0 ? make_float (generations)
                                                  : Qnil,
                                 intern (":status"), opt_string (status)));
    }
}

DEFUN ("cmacs-ai-media--balance", Fcmacs_ai_media__balance,
       Scmacs_ai_media__balance, 2, 2, 0,
       doc: /* Ask media client HANDLE what is left in the account.
CALLBACK gets a plist of :credits, :micro-usd, :generations and :status,
those the service knows, or (:error MESSAGE :code SYMBOL).  */)
  (Lisp_Object handle, Lisp_Object callback)
{
  Client *c = client_get (handle);

  if (c->service == SERVICE_MESHY)
    ai_meshy_client_balance_async (AI_MESHY_CLIENT (c->gen), NULL, on_balance,
                                   call_new (c, callback));
  else if (c->service == SERVICE_PIXELLAB)
    ai_pixellab_client_balance_async (AI_PIXELLAB_CLIENT (c->gen), NULL,
                                      on_balance, call_new (c, callback));
  else
    error ("cmacs-ai-media: %s does not say", service_name (c->service));
  return Qnil;
}

/* ── Probe ──────────────────────────────────────────────────────── */

static void
on_probed (GObject *src, GAsyncResult *res, gpointer user)
{
  Call *call = user;
  GError *err = NULL;

  if (!ai_acestep_client_probe_finish (AI_ACESTEP_CLIENT (src), res, &err))
    call_fail (call, err);
  else
    call_answer (call, list2 (intern (":ok"), Qt));
}

DEFUN ("cmacs-ai-media--probe", Fcmacs_ai_media__probe,
       Scmacs_ai_media__probe, 2, 2, 0,
       doc: /* Ask media client HANDLE's server whether it is there.
Queues nothing and costs nothing.  CALLBACK gets (:ok t), or (:error
MESSAGE :code SYMBOL).  Only ACE-Step answers this (GET /props).  */)
  (Lisp_Object handle, Lisp_Object callback)
{
  Client *c = client_get (handle);

  if (c->service != SERVICE_ACESTEP)
    error ("cmacs-ai-media: %s cannot be probed", service_name (c->service));
  ai_acestep_client_probe_async (AI_ACESTEP_CLIENT (c->gen), NULL, on_probed,
                                 call_new (c, callback));
  return Qnil;
}

void syms_of_cmacs_ai_media_defuns (void);
void
syms_of_cmacs_ai_media_defuns (void)
{
  DEFSYM (Qcmacs_ai_media_approve, "cmacs-ai-media-approve");

  defsubr (&Scmacs_ai_media__client);
  defsubr (&Scmacs_ai_media__client_free);
  defsubr (&Scmacs_ai_media__abilities);
  defsubr (&Scmacs_ai_media__request_hash);
  defsubr (&Scmacs_ai_media__approve);
  defsubr (&Scmacs_ai_media__submit);
  defsubr (&Scmacs_ai_media__estimate);
  defsubr (&Scmacs_ai_media__poll);
  defsubr (&Scmacs_ai_media__download);
  defsubr (&Scmacs_ai_media__cancel);
  defsubr (&Scmacs_ai_media__picture);
  defsubr (&Scmacs_ai_media__balance);
  defsubr (&Scmacs_ai_media__probe);
}

#endif /* HAVE_CMACS_AI */
