/*
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */

/* ctl-command.c --- CtlCommand base class, CtlSimpleCommand, and the
 * table-driven CtlMethodCommand. */

#include "ctl-command.h"

#include <math.h>
#include <string.h>

/* ── CtlCommand (abstract) ─────────────────────────────────────────── */

typedef struct
{
  gchar *name;
  gchar *summary;
  gchar *usage;
} CtlCommandPrivate;

enum
{
  PROP_0,
  PROP_NAME,
  PROP_SUMMARY,
  PROP_USAGE,
  N_PROPS
};

static GParamSpec *props[N_PROPS] = { NULL };

G_DEFINE_TYPE_WITH_PRIVATE (CtlCommand, ctl_command, G_TYPE_OBJECT)

#define GET_PRIV(obj) \
  ((CtlCommandPrivate *) ctl_command_get_instance_private (obj))

static void
ctl_command_set_property (GObject *object, guint prop_id,
                          const GValue *value, GParamSpec *pspec)
{
  CtlCommandPrivate *priv = GET_PRIV (CTL_COMMAND (object));
  switch (prop_id)
    {
    case PROP_NAME:
      g_free (priv->name);
      priv->name = g_value_dup_string (value);
      break;
    case PROP_SUMMARY:
      g_free (priv->summary);
      priv->summary = g_value_dup_string (value);
      break;
    case PROP_USAGE:
      g_free (priv->usage);
      priv->usage = g_value_dup_string (value);
      break;
    default:
      G_OBJECT_WARN_INVALID_PROPERTY_ID (object, prop_id, pspec);
    }
}

static void
ctl_command_get_property (GObject *object, guint prop_id,
                          GValue *value, GParamSpec *pspec)
{
  CtlCommandPrivate *priv = GET_PRIV (CTL_COMMAND (object));
  switch (prop_id)
    {
    case PROP_NAME:    g_value_set_string (value, priv->name);    break;
    case PROP_SUMMARY: g_value_set_string (value, priv->summary); break;
    case PROP_USAGE:   g_value_set_string (value, priv->usage);   break;
    default:
      G_OBJECT_WARN_INVALID_PROPERTY_ID (object, prop_id, pspec);
    }
}

static void
ctl_command_finalize (GObject *object)
{
  CtlCommandPrivate *priv = GET_PRIV (CTL_COMMAND (object));
  g_free (priv->name);
  g_free (priv->summary);
  g_free (priv->usage);
  G_OBJECT_CLASS (ctl_command_parent_class)->finalize (object);
}

static void
ctl_command_class_init (CtlCommandClass *klass)
{
  GObjectClass *object_class = G_OBJECT_CLASS (klass);

  object_class->set_property = ctl_command_set_property;
  object_class->get_property = ctl_command_get_property;
  object_class->finalize = ctl_command_finalize;

  props[PROP_NAME] = g_param_spec_string (
    "name", "Name", "Full command path, e.g. \"crispy eval\"",
    NULL, G_PARAM_READWRITE | G_PARAM_CONSTRUCT_ONLY);
  props[PROP_SUMMARY] = g_param_spec_string (
    "summary", "Summary", "One-line description",
    NULL, G_PARAM_READWRITE | G_PARAM_CONSTRUCT_ONLY);
  props[PROP_USAGE] = g_param_spec_string (
    "usage", "Usage", "Positional argument synopsis",
    NULL, G_PARAM_READWRITE | G_PARAM_CONSTRUCT_ONLY);
  g_object_class_install_properties (object_class, N_PROPS, props);
}

static void
ctl_command_init (CtlCommand *self)
{
  (void) self;
}

const gchar *
ctl_command_get_name (CtlCommand *self)
{
  return GET_PRIV (self)->name;
}

const gchar *
ctl_command_get_summary (CtlCommand *self)
{
  return GET_PRIV (self)->summary;
}

const gchar *
ctl_command_get_usage (CtlCommand *self)
{
  return GET_PRIV (self)->usage;
}

void
ctl_command_set_summary (CtlCommand *self, const gchar *summary)
{
  CtlCommandPrivate *priv;

  g_return_if_fail (CTL_IS_COMMAND (self));
  priv = GET_PRIV (self);
  g_free (priv->summary);
  priv->summary = g_strdup (summary);
}

gint
ctl_command_run (CtlCommand *self, CtlInvocation *inv, GError **error)
{
  g_return_val_if_fail (CTL_IS_COMMAND (self), CTL_EXIT_ERROR);
  return CTL_COMMAND_GET_CLASS (self)->run (self, inv, error);
}

gchar **
ctl_command_complete (CtlCommand *self, CtlInvocation *inv, gint argi,
                      const gchar *prefix)
{
  CtlCommandClass *klass = CTL_COMMAND_GET_CLASS (self);
  if (klass->complete == NULL)
    return NULL;
  return klass->complete (self, inv, argi, prefix);
}

const GOptionEntry *
ctl_command_get_option_entries (CtlCommand *self)
{
  CtlCommandClass *klass = CTL_COMMAND_GET_CLASS (self);
  if (klass->get_option_entries == NULL)
    return NULL;
  return klass->get_option_entries (self);
}

/* ── Typed words ───────────────────────────────────────────────────── */

gboolean
ctl_parse_arg (gchar type, const gchar *name, const gchar *value,
               CtlArgValue *out, GError **error)
{
  static const gchar *const yes[] = { "true", "t", "yes", "on", "1", NULL };
  static const gchar *const no[] = { "false", "nil", "no", "off", "0", NULL };
  const gchar *what = "an integer";
  gboolean ok = FALSE;

  switch (type)
    {
    case 'i':
      ok = g_ascii_string_to_signed (value, 10, G_MININT32, G_MAXINT32,
                                     &out->num, NULL);
      break;
    case 'x':
      ok = g_ascii_string_to_signed (value, 10, G_MININT64, G_MAXINT64,
                                     &out->num, NULL);
      break;
    case 'u':
    case 't':
      {
        guint64 v = 0;

        what = "a non-negative integer";
        ok = g_ascii_string_to_unsigned (
          value, 10, 0, type == 'u' ? G_MAXUINT32 : G_MAXUINT64, &v, NULL);
        out->num = (gint64) v;
      }
      break;
    case 'd':
      {
        gchar *end = NULL;

        what = "a number";
        out->real = g_ascii_strtod (value, &end);
        ok = end != value && *end == '\0' && isfinite (out->real);
      }
      break;
    case 'b':
      {
        gchar *word = g_ascii_strdown (value, -1);

        what = "true or false";
        out->flag = g_strv_contains (yes, word);
        ok = out->flag || g_strv_contains (no, word);
        g_free (word);
      }
      break;
    default:
      g_return_val_if_reached (FALSE);
    }

  if (!ok)
    g_set_error (error, CTL_ERROR, CTL_ERROR_USAGE,
                 "<%s> must be %s, not '%s'", name, what, value);
  return ok;
}

gboolean
ctl_check_n_args (gchar **argv, gint argc, gint max, GError **error)
{
  if (argc <= max)
    return TRUE;
  g_set_error (error, CTL_ERROR, CTL_ERROR_USAGE,
               "unexpected argument '%s' (quote a value that has spaces "
               "in it)", argv[max]);
  return FALSE;
}

/* ── CtlSimpleCommand ──────────────────────────────────────────────── */

struct _CtlSimpleCommand
{
  CtlCommand parent_instance;
  CtlCommandFunc func;
  const GOptionEntry *entries;
};

G_DEFINE_FINAL_TYPE (CtlSimpleCommand, ctl_simple_command,
                     CTL_TYPE_COMMAND)

/* How many positionals USAGE, a synopsis such as "START END", allows:
 * its words, or no limit when it has an ellipsis. */
static gint
usage_max_args (const gchar *usage)
{
  gchar **words;
  gint n = 0, k;

  if (usage == NULL)
    return 0;
  if (strstr (usage, "...") != NULL || strstr (usage, "\xe2\x80\xa6") != NULL)
    return G_MAXINT;
  words = g_strsplit (usage, " ", -1);
  for (k = 0; words[k] != NULL; k++)
    n += *words[k] != '\0';
  g_strfreev (words);
  return n;
}

static gint
simple_run (CtlCommand *self, CtlInvocation *inv, GError **error)
{
  CtlSimpleCommand *simple = CTL_SIMPLE_COMMAND (self);
  gint argc = 0;
  gchar **argv = ctl_invocation_get_args (inv, &argc);

  if (!ctl_check_n_args (argv, argc,
                         usage_max_args (ctl_command_get_usage (self)),
                         error))
    return CTL_EXIT_USAGE;
  return simple->func (self, inv, error);
}

static const GOptionEntry *
simple_get_option_entries (CtlCommand *self)
{
  return CTL_SIMPLE_COMMAND (self)->entries;
}

static void
ctl_simple_command_class_init (CtlSimpleCommandClass *klass)
{
  CTL_COMMAND_CLASS (klass)->run = simple_run;
  CTL_COMMAND_CLASS (klass)->get_option_entries =
    simple_get_option_entries;
}

static void
ctl_simple_command_init (CtlSimpleCommand *self)
{
  (void) self;
}

CtlCommand *
ctl_simple_command_new (const gchar *name, const gchar *summary,
                        const gchar *usage, CtlCommandFunc func)
{
  return ctl_simple_command_new_with_options (name, summary, usage,
                                              NULL, func);
}

CtlCommand *
ctl_simple_command_new_with_options (const gchar *name,
                                     const gchar *summary,
                                     const gchar *usage,
                                     const GOptionEntry *entries,
                                     CtlCommandFunc func)
{
  CtlSimpleCommand *self = g_object_new (CTL_TYPE_SIMPLE_COMMAND,
                                         "name", name,
                                         "summary", summary,
                                         "usage", usage,
                                         NULL);
  self->func = func;
  self->entries = entries;
  return CTL_COMMAND (self);
}

/* ── CtlMethodCommand ──────────────────────────────────────────────── */

struct _CtlMethodCommand
{
  CtlCommand parent_instance;
  const CtlMethodSpec *spec;
};

G_DEFINE_FINAL_TYPE (CtlMethodCommand, ctl_method_command,
                     CTL_TYPE_COMMAND)

/* How many of SPECS need a word of their own. */
static gint
count_required (gchar **specs)
{
  gint n = 0;

  for (; *specs != NULL; specs++)
    n += (*specs)[0] != 'D' && (*specs)[0] != 'A' && (*specs)[1] != '?';
  return n;
}

/* Build the params tuple from ARGSPEC + positional argv. */
static GVariant *
build_params (const gchar *argspec, CtlInvocation *inv, GError **error)
{
  GVariantBuilder builder;
  gchar **specs;
  gint si, argi = 0, argc = 0;
  gchar **argv = ctl_invocation_get_args (inv, &argc);

  if (argspec == NULL || *argspec == '\0')
    {
      ctl_check_n_args (argv, argc, 0, error);
      return NULL;
    }

  g_variant_builder_init (&builder, G_VARIANT_TYPE_TUPLE);
  specs = g_strsplit (argspec, " ", -1);

  for (si = 0; specs[si] != NULL; si++)
    {
      const gchar *spec = specs[si];
      gchar type = spec[0];
      gboolean optional = spec[1] == '?';
      const gchar *argname = strchr (spec, ':');
      const gchar *value = argi < argc ? argv[argi] : NULL;
      CtlArgValue typed = { 0, 0.0, FALSE };

      argname = argname != NULL ? argname + 1 : spec;

      if (type == 'D')
        {
          /* Remaining args are KEY=VALUE pairs. */
          GVariantBuilder dict;
          g_variant_builder_init (&dict, G_VARIANT_TYPE ("a{ss}"));
          for (; argi < argc; argi++)
            {
              gchar *eq = strchr (argv[argi], '=');
              if (eq == NULL)
                {
                  g_set_error (error, CTL_ERROR, CTL_ERROR_USAGE,
                               "expected KEY=VALUE, got '%s'", argv[argi]);
                  g_variant_builder_clear (&dict);
                  g_variant_builder_clear (&builder);
                  g_strfreev (specs);
                  return NULL;
                }
              *eq = '\0';
              g_variant_builder_add (&dict, "{ss}", argv[argi], eq + 1);
              *eq = '=';
            }
          g_variant_builder_add_value (&builder,
                                       g_variant_builder_end (&dict));
          continue;
        }

      if (type == 'A')
        {
          /* Remaining args, as one string array (possibly empty). */
          GVariantBuilder array;
          g_variant_builder_init (&array, G_VARIANT_TYPE ("as"));
          for (; argi < argc; argi++)
            g_variant_builder_add (&array, "s", argv[argi]);
          g_variant_builder_add_value (&builder,
                                       g_variant_builder_end (&array));
          continue;
        }

      /* The words left may be spoken for by what has to come after. */
      if (optional && argc - argi <= count_required (specs + si + 1))
        value = NULL;

      if (value == NULL && !optional)
        {
          g_set_error (error, CTL_ERROR, CTL_ERROR_USAGE,
                       "missing required argument <%s>", argname);
          g_variant_builder_clear (&builder);
          g_strfreev (specs);
          return NULL;
        }
      if (value != NULL)
        argi++;

      /* "" for an optional one is how to skip it. */
      if (value != NULL && *value == '\0' && optional && type != 'o')
        value = NULL;
      if (value != NULL && strchr ("iuxtdb", type) != NULL
          && !ctl_parse_arg (type, argname, value, &typed, error))
        {
          g_variant_builder_clear (&builder);
          g_strfreev (specs);
          return NULL;
        }

      switch (type)
        {
        case 's':
          g_variant_builder_add (&builder, "s",
                                 value != NULL ? value : "");
          break;
        case 'o':
          g_variant_builder_add (&builder, "o",
                                 value != NULL ? value : "/");
          break;
        case 'i':
          g_variant_builder_add (&builder, "i", (gint32) typed.num);
          break;
        case 'u':
          g_variant_builder_add (&builder, "u", (guint32) typed.num);
          break;
        case 'x':
          g_variant_builder_add (&builder, "x", typed.num);
          break;
        case 't':
          g_variant_builder_add (&builder, "t", (guint64) typed.num);
          break;
        case 'd':
          g_variant_builder_add (&builder, "d", typed.real);
          break;
        case 'b':
          g_variant_builder_add (&builder, "b", typed.flag);
          break;
        default:
          g_set_error (error, CTL_ERROR, CTL_ERROR_FAILED,
                       "bad argspec token '%s'", spec);
          g_variant_builder_clear (&builder);
          g_strfreev (specs);
          return NULL;
        }
    }

  g_strfreev (specs);
  if (!ctl_check_n_args (argv, argc, argi, error))
    {
      g_variant_builder_clear (&builder);
      return NULL;
    }
  return g_variant_builder_end (&builder);
}

/* Map a reply variant to a CtlResult per KIND.  EXIT_OUTPUT is
 * special-cased by the caller. */
static CtlResult *
result_for_reply (GVariant *reply, CtlReplyKind kind)
{
  switch (kind)
    {
    case CTL_REPLY_STRING:
      {
        /* Tolerant: (s) and (o) extract the string; any other reply
         * shape falls back to the printed tuple. */
        if (g_variant_is_of_type (reply, G_VARIANT_TYPE ("(s)")))
          {
            const gchar *s;
            g_variant_get (reply, "(&s)", &s);
            return ctl_result_new_scalar (s);
          }
        if (g_variant_is_of_type (reply, G_VARIANT_TYPE ("(o)")))
          {
            const gchar *s;
            g_variant_get (reply, "(&o)", &s);
            return ctl_result_new_scalar (s);
          }
        {
          gchar *printed = g_variant_print (reply, FALSE);
          CtlResult *result = ctl_result_new_scalar (printed);
          g_free (printed);
          return result;
        }
      }
    case CTL_REPLY_JSON:
      {
        const gchar *s;
        JsonParser *parser;
        CtlResult *result;
        g_variant_get (reply, "(&s)", &s);
        parser = json_parser_new ();
        if (json_parser_load_from_data (parser, s, -1, NULL))
          result = ctl_result_new_document (
            json_node_copy (json_parser_get_root (parser)));
        else
          result = ctl_result_new_scalar (s);
        g_object_unref (parser);
        return result;
      }
    case CTL_REPLY_BOOL:
    case CTL_REPLY_DONE:
      {
        gboolean b;
        g_variant_get (reply, "(b)", &b);
        return ctl_result_new_scalar (b ? "true" : "false");
      }
    case CTL_REPLY_INT:
      {
        gint i;
        gchar buf[32];
        g_variant_get (reply, "(i)", &i);
        g_snprintf (buf, sizeof buf, "%d", i);
        return ctl_result_new_scalar (buf);
      }
    case CTL_REPLY_STRLIST:
      {
        GVariantIter *iter;
        const gchar *s;
        JsonArray *rows = json_array_new ();
        g_variant_get (reply, "(as)", &iter);
        while (g_variant_iter_loop (iter, "&s", &s))
          json_array_add_string_element (rows, s);
        g_variant_iter_free (iter);
        return ctl_result_new_list (rows);
      }
    default:
      return ctl_result_new_scalar ("");
    }
}

gint
ctl_method_spec_run (const CtlMethodSpec *spec, CtlInvocation *inv,
                     GError **error)
{
  CtlTransport *transport;
  GVariant *params, *reply;
  GError *local = NULL;

  params = build_params (spec->argspec, inv, &local);
  if (local != NULL)
    {
      g_propagate_error (error, local);
      return CTL_EXIT_USAGE;
    }

  transport = ctl_invocation_get_transport (inv, error);
  if (transport == NULL)
    {
      if (params != NULL)
        g_variant_unref (g_variant_ref_sink (params));
      return CTL_EXIT_NO_INSTANCE;
    }

  reply = ctl_transport_call (transport, spec->iface, spec->method,
                              params,
                              ctl_invocation_get_timeout_ms (inv),
                              error);
  if (reply == NULL)
    return ctl_exit_code_for_error (error != NULL ? *error : NULL);

  if (spec->reply == CTL_REPLY_EXIT_OUTPUT)
    {
      gint code;
      const gchar *output;
      g_variant_get (reply, "(i&s)", &code, &output);
      fputs (output, stdout);
      if (*output != '\0' && output[strlen (output) - 1] != '\n')
        fputc ('\n', stdout);
      g_variant_unref (reply);
      return code == 0 ? CTL_EXIT_OK : CTL_EXIT_ERROR;
    }

  if (spec->reply == CTL_REPLY_NONE)
    {
      g_variant_unref (reply);
      return CTL_EXIT_OK;
    }

  {
    CtlResult *result = result_for_reply (reply, spec->reply);
    gboolean ok = ctl_invocation_emit (inv, result, error);
    ctl_result_unref (result);
    if (spec->reply == CTL_REPLY_DONE)
      {
        gboolean done;

        g_variant_get (reply, "(b)", &done);
        ok = ok && done;
      }
    g_variant_unref (reply);
    return ok ? CTL_EXIT_OK : CTL_EXIT_ERROR;
  }
}

static gint
method_run (CtlCommand *self, CtlInvocation *inv, GError **error)
{
  return ctl_method_spec_run (CTL_METHOD_COMMAND (self)->spec, inv, error);
}

static void
ctl_method_command_class_init (CtlMethodCommandClass *klass)
{
  CTL_COMMAND_CLASS (klass)->run = method_run;
}

static void
ctl_method_command_init (CtlMethodCommand *self)
{
  (void) self;
}

/* Derive a usage string from an argspec: "<code>" / "[buffer]"... */
gchar *
ctl_method_spec_usage (const gchar *argspec)
{
  GString *out;
  gchar **specs;
  gint si;

  if (argspec == NULL || *argspec == '\0')
    return g_strdup ("");

  out = g_string_new (NULL);
  specs = g_strsplit (argspec, " ", -1);
  for (si = 0; specs[si] != NULL; si++)
    {
      const gchar *colon = strchr (specs[si], ':');
      const gchar *argname = colon != NULL ? colon + 1 : specs[si];
      gboolean optional = specs[si][1] == '?';
      if (si > 0)
        g_string_append_c (out, ' ');
      if (specs[si][0] == 'D')
        g_string_append (out, "[KEY=VALUE...]");
      else
        g_string_append_printf (out, optional ? "[%s]" : "<%s>",
                                argname);
    }
  g_strfreev (specs);
  return g_string_free (out, FALSE);
}

CtlCommand *
ctl_method_command_new (const CtlMethodSpec *spec)
{
  gchar *usage = ctl_method_spec_usage (spec->argspec);
  CtlMethodCommand *self = g_object_new (CTL_TYPE_METHOD_COMMAND,
                                         "name", spec->name,
                                         "summary", spec->summary,
                                         "usage", usage,
                                         NULL);
  g_free (usage);
  self->spec = spec;
  return CTL_COMMAND (self);
}
