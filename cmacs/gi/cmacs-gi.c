/* cmacs-gi.c — GObject Introspection bridge for elisp
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * How it works:
 *  1. (gi-require NAMESPACE VERSION) loads a .typelib via
 *     g_irepository_require()
 *  2. CMacs reflects the typelib: enumerates functions, objects,
 *     interfaces, enums, structs, constants
 *  3. Each symbol is available via (gi-call) or lazy elisp wrappers
 *  4. Calling a GI function marshals elisp args → C args via
 *     g_function_info_invoke(), and marshals the return back
 */

#include <config.h>

#ifdef HAVE_CMACS_GI

#include "lisp.h"
#include "character.h"
#include "cmacs-gobject.h"

#include <girepository.h>
#include <string.h>

/* In-memory cache: namespace → loaded flag.
 * Typelib reflection is expensive; cache the results. */
static GHashTable *loaded_namespaces = NULL;

/* ──────────────────────────────────────────────────────────────────── */
/* GI argument marshaling                                              */
/* ──────────────────────────────────────────────────────────────────── */

static gboolean
cmacs_gi_lisp_to_arg (Lisp_Object obj, GITypeInfo *type_info,
                      GIArgument *arg)
{
  GITypeTag tag = g_type_info_get_tag (type_info);

  switch (tag)
    {
    case GI_TYPE_TAG_BOOLEAN:
      arg->v_boolean = !NILP (obj);
      return TRUE;

    case GI_TYPE_TAG_INT8:
      arg->v_int8 = (gint8)cmacs_lisp_to_signed (obj, G_MININT8,
                                                 G_MAXINT8);
      return TRUE;

    case GI_TYPE_TAG_UINT8:
      arg->v_uint8 = (guint8)cmacs_lisp_to_unsigned (obj, G_MAXUINT8);
      return TRUE;

    case GI_TYPE_TAG_INT16:
      arg->v_int16 = (gint16)cmacs_lisp_to_signed (obj, G_MININT16,
                                                   G_MAXINT16);
      return TRUE;

    case GI_TYPE_TAG_UINT16:
      arg->v_uint16 = (guint16)cmacs_lisp_to_unsigned (obj, G_MAXUINT16);
      return TRUE;

    case GI_TYPE_TAG_INT32:
      arg->v_int32 = (gint32)cmacs_lisp_to_signed (obj, G_MININT32,
                                                   G_MAXINT32);
      return TRUE;

    case GI_TYPE_TAG_UINT32:
      arg->v_uint32 = (guint32)cmacs_lisp_to_unsigned (obj, G_MAXUINT32);
      return TRUE;

    case GI_TYPE_TAG_INT64:
      arg->v_int64 = cmacs_lisp_to_signed (obj, G_MININT64, G_MAXINT64);
      return TRUE;

    case GI_TYPE_TAG_UINT64:
      arg->v_uint64 = cmacs_lisp_to_unsigned (obj, G_MAXUINT64);
      return TRUE;

    case GI_TYPE_TAG_FLOAT:
      /* XFLOATINT: CHECK_NUMBER admits integers of either kind, and
         XFLOAT_DATA reads a bignum's bytes as a double. */
      CHECK_NUMBER (obj);
      arg->v_float = (gfloat)XFLOATINT (obj);
      return TRUE;

    case GI_TYPE_TAG_DOUBLE:
      CHECK_NUMBER (obj);
      arg->v_double = XFLOATINT (obj);
      return TRUE;

    case GI_TYPE_TAG_UTF8:
    case GI_TYPE_TAG_FILENAME:
      if (NILP (obj))
        arg->v_string = NULL;
      else
        {
          CHECK_STRING (obj);
          arg->v_string = (gchar *)SSDATA (obj);
        }
      return TRUE;

    case GI_TYPE_TAG_UNICHAR:
      CHECK_CHARACTER (obj);
      arg->v_uint32 = (guint32)XFIXNAT (obj);
      return TRUE;

    case GI_TYPE_TAG_GTYPE:
      /* A type name string, or nil for G_TYPE_INVALID / "none". */
      if (NILP (obj))
        arg->v_size = G_TYPE_INVALID;
      else
        {
          CHECK_STRING (obj);
          arg->v_size = g_type_from_name (SSDATA (obj));
        }
      return TRUE;

    case GI_TYPE_TAG_INTERFACE:
      {
        GIBaseInfo *iface_info = g_type_info_get_interface (type_info);
        GIInfoType iface_type = g_base_info_get_type (iface_info);

        if (iface_type == GI_INFO_TYPE_OBJECT
            || iface_type == GI_INFO_TYPE_INTERFACE)
          {
            arg->v_pointer = cmacs_gobject_unwrap (obj);
            g_base_info_unref (iface_info);
            return TRUE;
          }

        if (iface_type == GI_INFO_TYPE_ENUM
            || iface_type == GI_INFO_TYPE_FLAGS)
          {
            g_base_info_unref (iface_info);
            if (iface_type == GI_INFO_TYPE_FLAGS)
              arg->v_uint32 = cmacs_lisp_to_flags (obj);
            else
              arg->v_int32 = (gint32)cmacs_lisp_to_signed (obj, G_MININT32,
                                                           G_MAXINT32);
            return TRUE;
          }

        /* A struct parameter takes a wrapped boxed value (or nil),
           the same currency gi-method's own instance argument uses. */
        if (iface_type == GI_INFO_TYPE_STRUCT
            || iface_type == GI_INFO_TYPE_BOXED
            || iface_type == GI_INFO_TYPE_UNION)
          {
            CmacsBoxedValue *bv = NILP (obj) ? NULL : cmacs_boxed_unwrap (obj);
            g_base_info_unref (iface_info);
            if (!NILP (obj) && bv == NULL)
              return FALSE;
            arg->v_pointer = bv != NULL ? bv->data : NULL;
            return TRUE;
          }

        g_base_info_unref (iface_info);
        return FALSE;
      }

    default:
      return FALSE;
    }
}

/* Make ARG, just marshalled from Lisp, the callee's to keep.

   cmacs_gi_lisp_to_arg lends: a Lisp string's own bytes, the object or
   boxed value the wrapper holds.  An in-argument annotated
   `transfer full' is one the callee frees, or unrefs, when it is done --
   so it freed string data in the middle of the Lisp heap, and dropped a
   reference the wrapper's finalizer drops again.  Called only once every
   argument has been marshalled, since that can signal and would leak the
   copies.  */
static void
cmacs_gi_arg_give (GIArgument *arg, GITypeInfo *type_info)
{
  switch (g_type_info_get_tag (type_info))
    {
    case GI_TYPE_TAG_UTF8:
    case GI_TYPE_TAG_FILENAME:
      arg->v_string = g_strdup (arg->v_string);
      break;

    case GI_TYPE_TAG_INTERFACE:
      if (arg->v_pointer != NULL)
        {
          GIBaseInfo *iface_info = g_type_info_get_interface (type_info);

          switch (g_base_info_get_type (iface_info))
            {
            case GI_INFO_TYPE_OBJECT:
            case GI_INFO_TYPE_INTERFACE:
              g_object_ref (G_OBJECT (arg->v_pointer));
              break;

            case GI_INFO_TYPE_STRUCT:
            case GI_INFO_TYPE_BOXED:
            case GI_INFO_TYPE_UNION:
              {
                GType gtype = g_registered_type_info_get_g_type (
                  (GIRegisteredTypeInfo *) iface_info);
                if (gtype != G_TYPE_NONE && gtype != G_TYPE_INVALID
                    && G_TYPE_IS_BOXED (gtype))
                  arg->v_pointer = g_boxed_copy (gtype, arg->v_pointer);
              }
              break;

            default:
              break;
            }
          g_base_info_unref (iface_info);
        }
      break;

    default:
      break;
    }
}

/* cmacs_gi_arg_give for every `transfer full' in-argument of CALLABLE.
   ARGS holds the in-arguments in order, without a method's instance.  */
static void
cmacs_gi_give_args (GICallableInfo *callable, GIArgument *args)
{
  gint n = g_callable_info_get_n_args (callable);

  for (gint i = 0; i < n; i++)
    {
      GIArgInfo *ai = g_callable_info_get_arg (callable, i);

      if (g_arg_info_get_direction (ai) != GI_DIRECTION_OUT)
        {
          if (g_arg_info_get_ownership_transfer (ai)
              == GI_TRANSFER_EVERYTHING)
            {
              GITypeInfo *ti = g_arg_info_get_type (ai);
              cmacs_gi_arg_give (args, ti);
              g_base_info_unref ((GIBaseInfo *) ti);
            }
          args++;
        }
      g_base_info_unref ((GIBaseInfo *) ai);
    }
}

/* Convert a returned GIArgument to Lisp and release what TRANSFER
   says the caller now owns.

   The release is the point.  A constructor's return is
   GI_TRANSFER_EVERYTHING: the object arrives with one reference that is
   ours, and cmacs_gobject_wrap takes another for the user-ptr, whose
   finalizer drops exactly one -- so every object a GI call returned
   leaked a reference for the life of the process, and every returned
   string its buffer.  Boxed structs, which GI also hands back owned, are
   copied into the wrapper and the original freed the same way.  */
static Lisp_Object
cmacs_gi_arg_to_lisp (GIArgument *arg, GITypeInfo *type_info,
                      GITransfer transfer)
{
  GITypeTag tag = g_type_info_get_tag (type_info);
  gboolean owned = (transfer == GI_TRANSFER_EVERYTHING);

  switch (tag)
    {
    case GI_TYPE_TAG_VOID:
      return Qnil;

    case GI_TYPE_TAG_BOOLEAN:
      return arg->v_boolean ? Qt : Qnil;

    case GI_TYPE_TAG_INT8:
      return make_fixnum (arg->v_int8);
    case GI_TYPE_TAG_UINT8:
      return make_fixnum (arg->v_uint8);
    case GI_TYPE_TAG_INT16:
      return make_fixnum (arg->v_int16);
    case GI_TYPE_TAG_UINT16:
      return make_fixnum (arg->v_uint16);
    case GI_TYPE_TAG_INT32:
      return make_fixnum (arg->v_int32);
    case GI_TYPE_TAG_UINT32:
      return make_fixnum ((EMACS_INT)arg->v_uint32);
    case GI_TYPE_TAG_INT64:
      return make_int (arg->v_int64);
    case GI_TYPE_TAG_UINT64:
      return make_uint (arg->v_uint64);

    case GI_TYPE_TAG_FLOAT:
      return make_float ((double)arg->v_float);
    case GI_TYPE_TAG_DOUBLE:
      return make_float (arg->v_double);

    case GI_TYPE_TAG_UNICHAR:
      return make_fixnum (arg->v_uint32);

    case GI_TYPE_TAG_GTYPE:
      return arg->v_size != G_TYPE_INVALID
        ? build_string (g_type_name ((GType) arg->v_size)) : Qnil;

    case GI_TYPE_TAG_UTF8:
    case GI_TYPE_TAG_FILENAME:
      {
        Lisp_Object result =
          arg->v_string ? build_string (arg->v_string) : Qnil;
        if (owned)
          g_free (arg->v_string);
        return result;
      }

    case GI_TYPE_TAG_INTERFACE:
      {
        GIBaseInfo *iface_info = g_type_info_get_interface (type_info);
        GIInfoType iface_type = g_base_info_get_type (iface_info);
        Lisp_Object result = Qnil;

        if ((iface_type == GI_INFO_TYPE_OBJECT
             || iface_type == GI_INFO_TYPE_INTERFACE)
            && arg->v_pointer != NULL)
          {
            GObject *obj = G_OBJECT (arg->v_pointer);
            /* A floating return (GInitiallyUnowned constructors) is
               ours whatever the annotation says once it is sunk. */
            if (g_object_is_floating (obj))
              {
                g_object_ref_sink (obj);
                owned = TRUE;
              }
            result = cmacs_gobject_wrap (obj);
            if (owned)
              g_object_unref (obj);
          }
        else if (iface_type == GI_INFO_TYPE_ENUM
                 || iface_type == GI_INFO_TYPE_FLAGS)
          result = make_fixnum (arg->v_int32);
        else if ((iface_type == GI_INFO_TYPE_STRUCT
                  || iface_type == GI_INFO_TYPE_BOXED
                  || iface_type == GI_INFO_TYPE_UNION)
                 && arg->v_pointer != NULL)
          {
            /* Only a registered boxed type can be copied and freed
               generically; a plain C struct has no GType and stays
               nil rather than becoming a pointer nothing can free. */
            GType gtype = g_registered_type_info_get_g_type (
              (GIRegisteredTypeInfo *) iface_info);
            if (gtype != G_TYPE_NONE && gtype != G_TYPE_INVALID
                && G_TYPE_IS_BOXED (gtype))
              {
                result = cmacs_boxed_wrap (gtype, arg->v_pointer);
                if (owned)
                  g_boxed_free (gtype, arg->v_pointer);
              }
          }

        g_base_info_unref (iface_info);
        return result;
      }

    default:
      return Qnil;
    }
}

/* ──────────────────────────────────────────────────────────────────── */
/* DEFUN primitives                                                    */
/* ──────────────────────────────────────────────────────────────────── */

DEFUN ("gi-require", Fgi_require, Sgi_require, 1, 2, 0,
       doc: /* Load a GObject Introspection typelib.
NAMESPACE is a string like \"Gio\", \"Gtk\", \"GLib\".
Optional VERSION is a string like \"2.0\", \"4.0\".
Returns non-nil on success, signals an error on failure. */)
  (Lisp_Object namespace, Lisp_Object version)
{
  GIRepository *repo;
  GError *err = NULL;
  const gchar *ns;
  const gchar *ver = NULL;

  CHECK_STRING (namespace);
  ns = SSDATA (namespace);

  if (!NILP (version))
    {
      CHECK_STRING (version);
      ver = SSDATA (version);
    }

  repo = g_irepository_get_default ();

  if (g_irepository_require (repo, ns, ver, 0, &err) == NULL)
    {
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      xsignal1 (Qgi_error, msg);
    }

  /* Record loaded namespace. */
  if (loaded_namespaces == NULL)
    loaded_namespaces = g_hash_table_new_full (g_str_hash, g_str_equal,
                                               g_free, NULL);
  g_hash_table_insert (loaded_namespaces, g_strdup (ns),
                       GINT_TO_POINTER (1));

  return Qt;
}

DEFUN ("gi-call", Fgi_call, Sgi_call, 2, MANY, 0,
       doc: /* Call a GI function.
NAMESPACE is a string (e.g., \"Gio\").
FUNCTION is a string (e.g., \"file_new_for_path\").
Remaining arguments are passed to the function.
usage: (gi-call NAMESPACE FUNCTION &rest ARGS) */)
  (ptrdiff_t nargs, Lisp_Object *args)
{
  GIRepository *repo;
  GIFunctionInfo *func_info;
  GICallableInfo *callable;
  gint n_gi_args;
  GIArgument *in_args = NULL;
  GIArgument retval;
  GError *err = NULL;
  gboolean ok;
  Lisp_Object result;
  gint in_count;
  gint arg_idx;

  if (nargs < 2)
    error ("gi-call requires at least NAMESPACE and FUNCTION");

  CHECK_STRING (args[0]);
  CHECK_STRING (args[1]);

  repo = g_irepository_get_default ();

  func_info = g_irepository_find_by_name (repo, SSDATA (args[0]),
                                          SSDATA (args[1]));
  if (func_info == NULL)
    error ("GI function '%s.%s' not found", SSDATA (args[0]),
           SSDATA (args[1]));

  if (g_base_info_get_type ((GIBaseInfo *)func_info) != GI_INFO_TYPE_FUNCTION)
    {
      g_base_info_unref ((GIBaseInfo *)func_info);
      error ("'%s.%s' is not a function", SSDATA (args[0]),
             SSDATA (args[1]));
    }

  callable = (GICallableInfo *)func_info;
  n_gi_args = g_callable_info_get_n_args (callable);

  /* Count in-args (skip out args). */
  in_count = 0;
  for (gint i = 0; i < n_gi_args; i++)
    {
      GIArgInfo *ai = g_callable_info_get_arg (callable, i);
      GIDirection dir = g_arg_info_get_direction (ai);
      if (dir == GI_DIRECTION_IN || dir == GI_DIRECTION_INOUT)
        in_count++;
      g_base_info_unref ((GIBaseInfo *)ai);
    }

  if (nargs - 2 < in_count)
    {
      g_base_info_unref ((GIBaseInfo *)func_info);
      error ("gi-call: %s.%s expects %d args, got %td",
             SSDATA (args[0]), SSDATA (args[1]),
             in_count, nargs - 2);
    }

  /* Marshal elisp args → GIArgument. */
  in_args = g_new0 (GIArgument, in_count > 0 ? in_count : 1);
  arg_idx = 0;

  for (gint i = 0; i < n_gi_args && arg_idx < in_count; i++)
    {
      GIArgInfo *ai = g_callable_info_get_arg (callable, i);
      GIDirection dir = g_arg_info_get_direction (ai);

      if (dir == GI_DIRECTION_IN || dir == GI_DIRECTION_INOUT)
        {
          GITypeInfo *ti = g_arg_info_get_type (ai);
          if (!cmacs_gi_lisp_to_arg (args[2 + arg_idx], ti,
                                     &in_args[arg_idx]))
            {
              g_base_info_unref ((GIBaseInfo *)ti);
              g_base_info_unref ((GIBaseInfo *)ai);
              g_free (in_args);
              g_base_info_unref ((GIBaseInfo *)func_info);
              error ("gi-call: cannot marshal arg %d for %s.%s",
                     arg_idx, SSDATA (args[0]), SSDATA (args[1]));
            }
          g_base_info_unref ((GIBaseInfo *)ti);
          arg_idx++;
        }

      g_base_info_unref ((GIBaseInfo *)ai);
    }

  cmacs_gi_give_args (callable, in_args);

  /* Invoke the function. */
  memset (&retval, 0, sizeof (retval));
  ok = g_function_info_invoke (func_info, in_args, in_count,
                               NULL, 0, &retval, &err);

  g_free (in_args);

  if (!ok)
    {
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      g_base_info_unref ((GIBaseInfo *)func_info);
      xsignal1 (Qgi_error, msg);
    }

  /* Marshal return value, releasing it when the callee gave it away. */
  {
    GITypeInfo *ret_type = g_callable_info_get_return_type (callable);
    result = cmacs_gi_arg_to_lisp (&retval, ret_type,
                                   g_callable_info_get_caller_owns (callable));
    g_base_info_unref ((GIBaseInfo *)ret_type);
  }

  g_base_info_unref ((GIBaseInfo *)func_info);
  return result;
}

DEFUN ("gi-method", Fgi_method, Sgi_method, 2, MANY, 0,
       doc: /* Call METHOD on a GObject or boxed type OBJECT via GI.
OBJECT is a wrapped GObject or boxed value.
METHOD is a string (method name).
Remaining arguments are passed to the method.
usage: (gi-method OBJECT METHOD &rest ARGS) */)
  (ptrdiff_t nargs, Lisp_Object *args)
{
  GObject *obj;
  CmacsBoxedValue *bv;
  GIRepository *repo;
  GIBaseInfo *owner_info = NULL;  /* GIObjectInfo or GIStructInfo */
  GIFunctionInfo *method_info = NULL;
  GICallableInfo *callable;
  gint n_gi_args;
  GIArgument *in_args = NULL;
  GIArgument retval;
  GError *err = NULL;
  gboolean ok;
  Lisp_Object result;
  gint in_count;
  gint arg_idx;
  const gchar *type_name;
  gpointer instance;  /* GObject* or boxed pointer */

  if (nargs < 2)
    error ("gi-method requires at least OBJECT and METHOD");

  CHECK_STRING (args[1]);

  obj = cmacs_gobject_unwrap (args[0]);
  bv = (obj == NULL) ? cmacs_boxed_unwrap (args[0]) : NULL;

  if (obj == NULL && bv == NULL)
    error ("Not a GObject or boxed type");

  repo = g_irepository_get_default ();

  if (obj != NULL)
    {
      /* ── GObject path ─────────────────────────────────────────── */
      instance = obj;
      type_name = G_OBJECT_TYPE_NAME (obj);

      /* Search loaded namespaces for this type. */
      {
        GIBaseInfo *base = NULL;
        gchar **loaded;
        gint i;

        loaded = g_irepository_get_loaded_namespaces (repo);
        for (i = 0; loaded[i] != NULL && base == NULL; i++)
          {
            const char *ns = loaded[i];
            size_t ns_len = strlen (ns);
            const char *short_name = type_name;
            const gchar *c_prefix = g_irepository_get_c_prefix (repo, ns);

            /* Strip the namespace's C prefix ("GtkButton" → "Button");
               the typelib's own c:prefix first, since Gio/GLib/GObject
               use "G" rather than their namespace name, then the
               namespace name, with or without version digits
               ("WebKit2" → "WebKit"). */
            if (c_prefix != NULL && *c_prefix != '\0'
                && strncmp (type_name, c_prefix, strlen (c_prefix)) == 0)
              short_name = type_name + strlen (c_prefix);
            else if (strncmp (type_name, ns, ns_len) == 0)
              short_name = type_name + ns_len;
            else
              {
                size_t base_len = ns_len;
                while (base_len > 0
                       && ns[base_len - 1] >= '0'
                       && ns[base_len - 1] <= '9')
                  base_len--;
                if (base_len > 0 && base_len < ns_len
                    && strncmp (type_name, ns, base_len) == 0)
                  short_name = type_name + base_len;
              }

            base = g_irepository_find_by_name (repo, ns, short_name);
          }
        g_strfreev (loaded);

        /* Fallback: resolve via GType when the C type prefix differs
           from the GI namespace name (e.g. JSCValue →
           JavaScriptCore.Value). */
        if (base == NULL)
          {
            GType gtype = G_OBJECT_TYPE (obj);
            base = g_irepository_find_by_gtype (repo, gtype);
          }

        if (base == NULL)
          error ("GI type info not found for '%s'", type_name);

        if (g_base_info_get_type (base) != GI_INFO_TYPE_OBJECT)
          {
            g_base_info_unref (base);
            error ("'%s' is not a GObject type in GI", type_name);
          }

        owner_info = base;
      }

      method_info = g_object_info_find_method ((GIObjectInfo *)owner_info,
                                               SSDATA (args[1]));
    }
  else
    {
      /* ── Boxed type path ──────────────────────────────────────── */
      instance = bv->data;
      type_name = g_type_name (bv->type);

      owner_info = g_irepository_find_by_gtype (repo, bv->type);
      if (owner_info == NULL)
        error ("GI type info not found for boxed type '%s'", type_name);

      GIInfoType info_type = g_base_info_get_type (owner_info);
      if (info_type != GI_INFO_TYPE_STRUCT
          && info_type != GI_INFO_TYPE_BOXED)
        {
          g_base_info_unref (owner_info);
          error ("'%s' is not a struct/boxed type in GI", type_name);
        }

      method_info = g_struct_info_find_method ((GIStructInfo *)owner_info,
                                               SSDATA (args[1]));
    }

  if (method_info == NULL)
    {
      g_base_info_unref (owner_info);
      error ("GI method '%s' not found on type '%s'",
             SSDATA (args[1]), type_name);
    }

  callable = (GICallableInfo *)method_info;
  n_gi_args = g_callable_info_get_n_args (callable);

  /* Count in-args. */
  in_count = 1; /* instance arg */
  for (gint i = 0; i < n_gi_args; i++)
    {
      GIArgInfo *ai = g_callable_info_get_arg (callable, i);
      GIDirection dir = g_arg_info_get_direction (ai);
      if (dir == GI_DIRECTION_IN || dir == GI_DIRECTION_INOUT)
        in_count++;
      g_base_info_unref ((GIBaseInfo *)ai);
    }

  /* Marshal args. */
  in_args = g_new0 (GIArgument, in_count);
  in_args[0].v_pointer = instance;
  arg_idx = 1;

  for (gint i = 0; i < n_gi_args && arg_idx < in_count; i++)
    {
      GIArgInfo *ai = g_callable_info_get_arg (callable, i);
      GIDirection dir = g_arg_info_get_direction (ai);

      if (dir == GI_DIRECTION_IN || dir == GI_DIRECTION_INOUT)
        {
          gint lisp_idx = 2 + (arg_idx - 1);
          if (lisp_idx >= nargs)
            {
              /* If the parameter is nullable or optional, default to
                 NULL rather than erroring.  This handles API additions
                 like WebKit2 4.1's world_name on
                 register_script_message_handler. */
              if (g_arg_info_may_be_null (ai)
                  || g_arg_info_is_optional (ai))
                {
                  in_args[arg_idx].v_pointer = NULL;
                  arg_idx++;
                  g_base_info_unref ((GIBaseInfo *)ai);
                  continue;
                }
              g_base_info_unref ((GIBaseInfo *)ai);
              g_free (in_args);
              g_base_info_unref ((GIBaseInfo *)method_info);
              g_base_info_unref (owner_info);
              error ("gi-method: not enough args for '%s'",
                     SSDATA (args[1]));
            }

          GITypeInfo *ti = g_arg_info_get_type (ai);
          if (!cmacs_gi_lisp_to_arg (args[lisp_idx], ti,
                                     &in_args[arg_idx]))
            {
              g_base_info_unref ((GIBaseInfo *)ti);
              g_base_info_unref ((GIBaseInfo *)ai);
              g_free (in_args);
              g_base_info_unref ((GIBaseInfo *)method_info);
              g_base_info_unref (owner_info);
              error ("gi-method: cannot marshal arg %d", arg_idx - 1);
            }
          g_base_info_unref ((GIBaseInfo *)ti);
          arg_idx++;
        }

      g_base_info_unref ((GIBaseInfo *)ai);
    }

  cmacs_gi_give_args (callable, in_args + 1);
  /* A method can take its instance over as well.  */
  if (g_callable_info_get_instance_ownership_transfer (callable)
      == GI_TRANSFER_EVERYTHING)
    {
      if (obj != NULL)
        g_object_ref (obj);
      else
        in_args[0].v_pointer = g_boxed_copy (bv->type, bv->data);
    }

  /* Invoke. */
  memset (&retval, 0, sizeof (retval));
  ok = g_function_info_invoke (method_info, in_args, in_count,
                               NULL, 0, &retval, &err);

  g_free (in_args);

  if (!ok)
    {
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      g_base_info_unref ((GIBaseInfo *)method_info);
      g_base_info_unref (owner_info);
      xsignal1 (Qgi_error, msg);
    }

  /* Marshal return value, releasing it when the callee gave it away. */
  {
    GITypeInfo *ret_type = g_callable_info_get_return_type (callable);
    result = cmacs_gi_arg_to_lisp (&retval, ret_type,
                                   g_callable_info_get_caller_owns (callable));
    g_base_info_unref ((GIBaseInfo *)ret_type);
  }

  g_base_info_unref ((GIBaseInfo *)method_info);
  g_base_info_unref (owner_info);
  return result;
}

DEFUN ("gi-enum", Fgi_enum, Sgi_enum, 3, 3, 0,
       doc: /* Resolve an enum value.
NAMESPACE, ENUM, and MEMBER are all strings.
Returns the integer value. */)
  (Lisp_Object namespace, Lisp_Object enumname, Lisp_Object member)
{
  GIRepository *repo;
  GIBaseInfo *info;
  GIEnumInfo *enum_info;
  gint n_values;
  gint i;

  CHECK_STRING (namespace);
  CHECK_STRING (enumname);
  CHECK_STRING (member);

  repo = g_irepository_get_default ();
  info = g_irepository_find_by_name (repo, SSDATA (namespace),
                                     SSDATA (enumname));
  if (info == NULL)
    error ("GI enum '%s.%s' not found", SSDATA (namespace),
           SSDATA (enumname));

  if (g_base_info_get_type (info) != GI_INFO_TYPE_ENUM
      && g_base_info_get_type (info) != GI_INFO_TYPE_FLAGS)
    {
      g_base_info_unref (info);
      error ("'%s.%s' is not an enum", SSDATA (namespace),
             SSDATA (enumname));
    }

  enum_info = (GIEnumInfo *)info;
  n_values = g_enum_info_get_n_values (enum_info);

  for (i = 0; i < n_values; i++)
    {
      GIValueInfo *vi = g_enum_info_get_value (enum_info, i);
      const gchar *name = g_base_info_get_name ((GIBaseInfo *)vi);

      if (strcmp (name, SSDATA (member)) == 0)
        {
          gint64 val = g_value_info_get_value (vi);
          g_base_info_unref ((GIBaseInfo *)vi);
          g_base_info_unref (info);
          return make_int (val);
        }
      g_base_info_unref ((GIBaseInfo *)vi);
    }

  g_base_info_unref (info);
  error ("GI enum member '%s' not found in '%s.%s'",
         SSDATA (member), SSDATA (namespace), SSDATA (enumname));
}

DEFUN ("gi-list-functions", Fgi_list_functions, Sgi_list_functions,
       1, 1, 0,
       doc: /* Return a list of function names in NAMESPACE. */)
  (Lisp_Object namespace)
{
  GIRepository *repo;
  gint n_infos;
  gint i;
  Lisp_Object result = Qnil;

  CHECK_STRING (namespace);

  repo = g_irepository_get_default ();
  n_infos = g_irepository_get_n_infos (repo, SSDATA (namespace));

  for (i = 0; i < n_infos; i++)
    {
      GIBaseInfo *info = g_irepository_get_info (repo,
                                                 SSDATA (namespace), i);
      GIInfoType type = g_base_info_get_type (info);

      if (type == GI_INFO_TYPE_FUNCTION)
        result = Fcons (build_string (g_base_info_get_name (info)),
                        result);

      g_base_info_unref (info);
    }

  return Fnreverse (result);
}

DEFUN ("gi-function-info", Fgi_function_info, Sgi_function_info,
       2, 2, 0,
       doc: /* Return signature info for FUNCTION in NAMESPACE.
Returns an alist with keys: name, args, return-type. */)
  (Lisp_Object namespace, Lisp_Object function)
{
  GIRepository *repo;
  GIFunctionInfo *func_info;
  GICallableInfo *callable;
  gint n_args;
  gint i;
  Lisp_Object arg_list = Qnil;
  Lisp_Object result;

  CHECK_STRING (namespace);
  CHECK_STRING (function);

  repo = g_irepository_get_default ();
  func_info = (GIFunctionInfo *)g_irepository_find_by_name (
    repo, SSDATA (namespace), SSDATA (function));

  if (func_info == NULL)
    return Qnil;

  callable = (GICallableInfo *)func_info;
  n_args = g_callable_info_get_n_args (callable);

  for (i = 0; i < n_args; i++)
    {
      GIArgInfo *ai = g_callable_info_get_arg (callable, i);
      GITypeInfo *ti = g_arg_info_get_type (ai);
      const gchar *arg_name = g_base_info_get_name ((GIBaseInfo *)ai);
      GITypeTag tag = g_type_info_get_tag (ti);

      Lisp_Object entry = Fcons (build_string (arg_name),
                                 build_string (g_type_tag_to_string (tag)));
      arg_list = Fcons (entry, arg_list);

      g_base_info_unref ((GIBaseInfo *)ti);
      g_base_info_unref ((GIBaseInfo *)ai);
    }

  /* Return type. */
  {
    GITypeInfo *ret = g_callable_info_get_return_type (callable);
    GITypeTag ret_tag = g_type_info_get_tag (ret);

    result = list3 (
      Fcons (intern_c_string ("name"),
             build_string (g_base_info_get_name ((GIBaseInfo *)func_info))),
      Fcons (intern_c_string ("args"), Fnreverse (arg_list)),
      Fcons (intern_c_string ("return-type"),
             build_string (g_type_tag_to_string (ret_tag))));

    g_base_info_unref ((GIBaseInfo *)ret);
  }

  g_base_info_unref ((GIBaseInfo *)func_info);
  return result;
}

/* ──────────────────────────────────────────────────────────────────── */
/* Init                                                                */
/* ──────────────────────────────────────────────────────────────────── */

void
syms_of_cmacs_gi (void)
{
  DEFSYM (Qgi_error, "gi-error");

  Fput (Qgi_error, Qerror_conditions,
        Fcons (Qgi_error, Fcons (Qerror, Qnil)));
  Fput (Qgi_error, Qerror_message,
        build_string ("GObject Introspection error"));

  defsubr (&Sgi_require);
  defsubr (&Sgi_call);
  defsubr (&Sgi_method);
  defsubr (&Sgi_enum);
  defsubr (&Sgi_list_functions);
  defsubr (&Sgi_function_info);
}

#endif /* HAVE_CMACS_GI */
