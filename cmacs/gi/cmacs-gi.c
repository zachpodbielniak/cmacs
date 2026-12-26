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
 *     g_function_info_invoke(), and marshals the return and the out
 *     arguments back (cmacs_gi_invoke, for functions and methods alike)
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
/* One call                                                            */
/* ──────────────────────────────────────────────────────────────────── */

/* Everything one call needs, freed by the specpdl however it ends: the
   marshallers signal, and `xsignal' longjmps past any cleanup written
   after the body.  */
typedef struct
{
  GIFunctionInfo *func;         /* owned */
  gchar          *label;        /* "Graylib.Color.new", for messages */
  gint            n;            /* arguments in the introspection data */
  GIArgInfo     **ai;           /* n, owned */
  GITypeInfo    **ti;           /* n, owned */
  GIDirection    *dir;          /* n */
  gint           *hidden;       /* n: the length of some array, 2 once set */
  GIArgument     *slot;         /* n: an in value, or where an out lands */
  gint           *lisp;         /* n: which Lisp argument, or -1 */
  GIArgument     *in;           /* what the invoke takes */
  GIArgument     *out;
  GPtrArray      *mine;         /* memory lent to the callee */
  GPtrArray      *given;        /* memory it takes over if it is called */
} CmacsGiCall;

static void
cmacs_gi_call_free (void *p)
{
  CmacsGiCall *c = p;

  for (gint i = 0; i < c->n; i++)
    {
      if (c->ti[i] != NULL)
        g_base_info_unref ((GIBaseInfo *) c->ti[i]);
      if (c->ai[i] != NULL)
        g_base_info_unref ((GIBaseInfo *) c->ai[i]);
    }
  g_ptr_array_unref (c->mine);
  g_ptr_array_unref (c->given);
  g_free (c->ai);
  g_free (c->ti);
  g_free (c->dir);
  g_free (c->hidden);
  g_free (c->slot);
  g_free (c->lisp);
  g_free (c->in);
  g_free (c->out);
  g_free (c->label);
  g_base_info_unref ((GIBaseInfo *) c->func);
  g_free (c);
}

static AVOID cmacs_gi_signal (const char *, ...) G_GNUC_PRINTF (1, 2);
static AVOID
cmacs_gi_signal (const char *format, ...)
{
  va_list ap;
  gchar *text;
  Lisp_Object msg;

  va_start (ap, format);
  text = g_strdup_vprintf (format, ap);
  va_end (ap);
  msg = build_string (text);
  g_free (text);
  xsignal1 (Qgi_error, msg);
}

/* Signal that argument I of C will not do, because of WHY.  */
static AVOID
cmacs_gi_bad_arg (CmacsGiCall *c, gint i, const char *why)
{
  cmacs_gi_signal ("%s: argument `%s': %s", c->label,
                   g_base_info_get_name ((GIBaseInfo *) c->ai[i]), why);
}

/* ──────────────────────────────────────────────────────────────────── */
/* GI argument marshaling                                              */
/* ──────────────────────────────────────────────────────────────────── */

/* Whether NAME, as Lisp or C spells it, is MEMBER of an enumeration:
   `ground-truth', :ground-truth and "ground_truth" are the same.  */
static gboolean
cmacs_gi_same_member (const char *name, const char *member)
{
  if (*name == ':')
    name++;
  for (; *name != '\0' && *member != '\0'; name++, member++)
    if ((*name == '-' ? '_' : *name) != (*member == '-' ? '_' : *member))
      return FALSE;
  return *name == *member;
}

/* The value of OBJ, a symbol or a string, in ENUM_INFO.  The error lists
   the members: there are rarely many, and the name is the question.  */
static gint64
cmacs_gi_member_value (Lisp_Object obj, GIEnumInfo *enum_info)
{
  Lisp_Object name = SYMBOLP (obj) ? SYMBOL_NAME (obj) : obj;
  gint n = g_enum_info_get_n_values (enum_info);
  GString *known;
  Lisp_Object msg;

  CHECK_STRING (name);
  for (gint i = 0; i < n; i++)
    {
      GIValueInfo *vi = g_enum_info_get_value (enum_info, i);
      gint64 value = g_value_info_get_value (vi);
      gboolean same
        = cmacs_gi_same_member (SSDATA (name),
                                g_base_info_get_name ((GIBaseInfo *) vi));

      g_base_info_unref ((GIBaseInfo *) vi);
      if (same)
        return value;
    }

  known = g_string_new (NULL);
  g_string_printf (known, "`%s' is not a member of %s.%s; it has",
                   SSDATA (name),
                   g_base_info_get_namespace ((GIBaseInfo *) enum_info),
                   g_base_info_get_name ((GIBaseInfo *) enum_info));
  for (gint i = 0; i < n && i < 40; i++)
    {
      GIValueInfo *vi = g_enum_info_get_value (enum_info, i);
      g_string_append_printf (known, " %s",
                              g_base_info_get_name ((GIBaseInfo *) vi));
      g_base_info_unref ((GIBaseInfo *) vi);
    }
  msg = build_string (known->str);
  g_string_free (known, TRUE);
  xsignal1 (Qgi_error, msg);
}

/* An enumeration value: an integer, or the member's name.  */
static gint32
cmacs_gi_enum_arg (Lisp_Object obj, GIEnumInfo *enum_info)
{
  if ((SYMBOLP (obj) && !NILP (obj)) || STRINGP (obj))
    return (gint32) cmacs_gi_member_value (obj, enum_info);
  return (gint32) cmacs_lisp_to_signed (obj, G_MININT32, G_MAXINT32);
}

/* A set of flags: an integer, a member's name, or a list of either.  */
static guint32
cmacs_gi_flags_arg (Lisp_Object obj, GIEnumInfo *enum_info)
{
  guint32 flags = 0;

  if (NILP (obj))
    return 0;
  if (SYMBOLP (obj) || STRINGP (obj))
    return (guint32) cmacs_gi_member_value (obj, enum_info);
  if (!CONSP (obj))
    return cmacs_lisp_to_flags (obj);
  FOR_EACH_TAIL (obj)
    flags |= cmacs_gi_flags_arg (XCAR (obj), enum_info);
  CHECK_LIST_END (obj, obj);
  return flags;
}

/* The bytes one element of a C array of TYPE_INFO takes, or 0 for an
   element this file does not know how to convert.  Structs laid out in
   the array itself are among those.  */
static gsize
cmacs_gi_element_size (GITypeInfo *type_info)
{
  switch (g_type_info_get_tag (type_info))
    {
    case GI_TYPE_TAG_INT8:
    case GI_TYPE_TAG_UINT8:
      return 1;
    case GI_TYPE_TAG_INT16:
    case GI_TYPE_TAG_UINT16:
      return 2;
    case GI_TYPE_TAG_BOOLEAN:
    case GI_TYPE_TAG_INT32:
    case GI_TYPE_TAG_UINT32:
    case GI_TYPE_TAG_UNICHAR:
    case GI_TYPE_TAG_FLOAT:
      return 4;
    case GI_TYPE_TAG_INT64:
    case GI_TYPE_TAG_UINT64:
    case GI_TYPE_TAG_DOUBLE:
      return 8;
    case GI_TYPE_TAG_UTF8:
    case GI_TYPE_TAG_FILENAME:
      return sizeof (gpointer);
    case GI_TYPE_TAG_INTERFACE:
      {
        GIBaseInfo *iface = g_type_info_get_interface (type_info);
        GIInfoType kind = g_base_info_get_type (iface);

        g_base_info_unref (iface);
        if (kind == GI_INFO_TYPE_ENUM || kind == GI_INFO_TYPE_FLAGS)
          return 4;
        if (kind == GI_INFO_TYPE_OBJECT || kind == GI_INFO_TYPE_INTERFACE)
          return sizeof (gpointer);
        return 0;
      }
    default:
      return 0;
    }
}

static void cmacs_gi_lisp_to_arg (CmacsGiCall *, gint, Lisp_Object,
                                  GITypeInfo *, GITransfer, GIArgument *);

static gsize cmacs_gi_get_length (GIArgument *, GITypeInfo *);

/* Give a length argument the value LEN.  Arrays can share one.  */
static void
cmacs_gi_set_length (CmacsGiCall *c, gint i, ptrdiff_t len)
{
  if (c->hidden[i] == 2
      && cmacs_gi_get_length (&c->slot[i], c->ti[i]) != (gsize) len)
    cmacs_gi_bad_arg (c, i, "the arrays it counts differ in length");
  c->hidden[i] = 2;
  cmacs_gi_lisp_to_arg (c, i, make_int (len), c->ti[i],
                        GI_TRANSFER_NOTHING, &c->slot[i]);
}

/* What a length argument says.  */
static gsize
cmacs_gi_get_length (GIArgument *arg, GITypeInfo *type_info)
{
  switch (g_type_info_get_tag (type_info))
    {
    case GI_TYPE_TAG_INT8:   return (gsize) MAX (arg->v_int8, 0);
    case GI_TYPE_TAG_UINT8:  return arg->v_uint8;
    case GI_TYPE_TAG_INT16:  return (gsize) MAX (arg->v_int16, 0);
    case GI_TYPE_TAG_UINT16: return arg->v_uint16;
    case GI_TYPE_TAG_INT32:  return (gsize) MAX (arg->v_int32, 0);
    case GI_TYPE_TAG_UINT32: return arg->v_uint32;
    case GI_TYPE_TAG_INT64:  return (gsize) MAX (arg->v_int64, 0);
    case GI_TYPE_TAG_UINT64: return arg->v_uint64;
    default:                 return 0;
    }
}

/* Marshal OBJ -- a list, a vector, or a string for bytes -- as the C array
   argument I of C, and fill in the argument that holds its length.  */
static void
cmacs_gi_lisp_to_array (CmacsGiCall *c, gint i, Lisp_Object obj,
                        GITypeInfo *type_info, GITransfer transfer,
                        GIArgument *arg)
{
  GITypeInfo *element;
  GITypeTag tag;
  gsize size;
  gint fixed, length;
  ptrdiff_t n;
  gchar *data;

  if (g_type_info_get_array_type (type_info) != GI_ARRAY_TYPE_C)
    cmacs_gi_bad_arg (c, i, "only plain C arrays can be passed");

  element = g_type_info_get_param_type (type_info, 0);
  tag = g_type_info_get_tag (element);
  size = cmacs_gi_element_size (element);
  /* Released with the call: any element may signal.  */
  record_unwind_protect_ptr ((void (*) (void *)) g_base_info_unref, element);

  if (size == 0)
    cmacs_gi_bad_arg (c, i, "arrays of this type cannot be passed");

  if (STRINGP (obj))
    {
      if (size != 1)
        cmacs_gi_bad_arg (c, i, "a string only stands for an array of bytes");
      n = SBYTES (obj);
    }
  else if (VECTORP (obj) || NILP (obj) || CONSP (obj))
    n = XFIXNUM (Flength (obj));
  else
    wrong_type_argument (Qsequencep, obj);

  fixed = g_type_info_get_array_fixed_size (type_info);
  length = g_type_info_get_array_length (type_info);
  if (fixed >= 0 && n != fixed)
    cmacs_gi_signal ("%s: argument `%s' takes %d elements, got %td",
                     c->label,
                     g_base_info_get_name ((GIBaseInfo *) c->ai[i]),
                     fixed, n);
  if (fixed < 0 && length < 0
      && !g_type_info_is_zero_terminated (type_info))
    cmacs_gi_bad_arg (c, i, "the introspection data does not say how long"
                      " this array has to be");

  /* One element of zeroes ends it, whether or not the callee looks.  */
  data = g_malloc0_n ((gsize) n + 1, size);
  g_ptr_array_add (transfer == GI_TRANSFER_NOTHING ? c->mine : c->given,
                   data);
  arg->v_pointer = data;

  if (STRINGP (obj))
    memcpy (data, SDATA (obj), (size_t) n);
  else
    for (ptrdiff_t k = 0; k < n; k++)
      {
        GIArgument one;

        memset (&one, 0, sizeof one);
        cmacs_gi_lisp_to_arg (c, i,
                              VECTORP (obj) ? AREF (obj, k) : XCAR (obj),
                              element,
                              transfer == GI_TRANSFER_EVERYTHING
                              ? GI_TRANSFER_EVERYTHING : GI_TRANSFER_NOTHING,
                              &one);
        /* Every member of the union starts at its first byte.  */
        memcpy (data + (gsize) k * size, &one, size);
        if (transfer == GI_TRANSFER_EVERYTHING
            && tag == GI_TYPE_TAG_INTERFACE && size == sizeof (gpointer)
            && one.v_pointer != NULL)
          g_object_ref (G_OBJECT (one.v_pointer));
        if (!VECTORP (obj))
          obj = XCDR (obj);
      }

  if (length >= 0 && length < c->n && c->hidden[length])
    cmacs_gi_set_length (c, length, n);
}

/* Marshal OBJ into ARG as argument I of C.  TYPE_INFO is the argument's
   type, or an element's.  Memory goes to C, which lends it to the callee
   or gives it away as TRANSFER says; an object or boxed value given away
   is referenced or copied by cmacs_gi_arg_give, once nothing can signal
   any more.  */
static void
cmacs_gi_lisp_to_arg (CmacsGiCall *c, gint i, Lisp_Object obj,
                      GITypeInfo *type_info, GITransfer transfer,
                      GIArgument *arg)
{
  switch (g_type_info_get_tag (type_info))
    {
    case GI_TYPE_TAG_VOID:
      /* gpointer: nothing of Lisp's can be behind it.  */
      if (!NILP (obj))
        cmacs_gi_bad_arg (c, i, "only nil can be passed as a bare pointer");
      arg->v_pointer = NULL;
      return;

    case GI_TYPE_TAG_BOOLEAN:
      arg->v_boolean = !NILP (obj);
      return;

    case GI_TYPE_TAG_INT8:
      arg->v_int8 = (gint8)cmacs_lisp_to_signed (obj, G_MININT8,
                                                 G_MAXINT8);
      return;

    case GI_TYPE_TAG_UINT8:
      arg->v_uint8 = (guint8)cmacs_lisp_to_unsigned (obj, G_MAXUINT8);
      return;

    case GI_TYPE_TAG_INT16:
      arg->v_int16 = (gint16)cmacs_lisp_to_signed (obj, G_MININT16,
                                                   G_MAXINT16);
      return;

    case GI_TYPE_TAG_UINT16:
      arg->v_uint16 = (guint16)cmacs_lisp_to_unsigned (obj, G_MAXUINT16);
      return;

    case GI_TYPE_TAG_INT32:
      arg->v_int32 = (gint32)cmacs_lisp_to_signed (obj, G_MININT32,
                                                   G_MAXINT32);
      return;

    case GI_TYPE_TAG_UINT32:
      arg->v_uint32 = (guint32)cmacs_lisp_to_unsigned (obj, G_MAXUINT32);
      return;

    case GI_TYPE_TAG_INT64:
      arg->v_int64 = cmacs_lisp_to_signed (obj, G_MININT64, G_MAXINT64);
      return;

    case GI_TYPE_TAG_UINT64:
      arg->v_uint64 = cmacs_lisp_to_unsigned (obj, G_MAXUINT64);
      return;

    case GI_TYPE_TAG_FLOAT:
      /* XFLOATINT: CHECK_NUMBER admits integers of either kind, and
         XFLOAT_DATA reads a bignum's bytes as a double. */
      CHECK_NUMBER (obj);
      arg->v_float = (gfloat)XFLOATINT (obj);
      return;

    case GI_TYPE_TAG_DOUBLE:
      CHECK_NUMBER (obj);
      arg->v_double = XFLOATINT (obj);
      return;

    case GI_TYPE_TAG_UTF8:
    case GI_TYPE_TAG_FILENAME:
      arg->v_string = NULL;
      if (!NILP (obj))
        {
          /* A copy even when it is only lent: the callee may call back
             into Lisp, and a garbage collection moves string data.  */
          CHECK_STRING (obj);
          arg->v_string = g_strndup (SSDATA (obj), (gsize) SBYTES (obj));
          g_ptr_array_add (transfer == GI_TRANSFER_EVERYTHING
                           ? c->given : c->mine, arg->v_string);
        }
      return;

    case GI_TYPE_TAG_UNICHAR:
      CHECK_CHARACTER (obj);
      arg->v_uint32 = (guint32)XFIXNAT (obj);
      return;

    case GI_TYPE_TAG_GTYPE:
      /* A type name string, or nil for G_TYPE_INVALID / "none". */
      if (NILP (obj))
        arg->v_size = G_TYPE_INVALID;
      else
        {
          CHECK_STRING (obj);
          arg->v_size = g_type_from_name (SSDATA (obj));
        }
      return;

    case GI_TYPE_TAG_ARRAY:
      if (NILP (obj) && g_arg_info_may_be_null (c->ai[i]))
        /* Its length stays 0, or what another array says. */
        arg->v_pointer = NULL;
      else
        cmacs_gi_lisp_to_array (c, i, obj, type_info, transfer, arg);
      return;

    case GI_TYPE_TAG_GLIST:
    case GI_TYPE_TAG_GSLIST:
      /* The empty list is NULL. */
      if (!NILP (obj))
        cmacs_gi_bad_arg (c, i, "lists cannot be passed");
      arg->v_pointer = NULL;
      return;

    case GI_TYPE_TAG_GHASH:
    case GI_TYPE_TAG_ERROR:
      if (!NILP (obj) || !g_arg_info_may_be_null (c->ai[i]))
        cmacs_gi_bad_arg (c, i, "values of this type cannot be passed");
      arg->v_pointer = NULL;
      return;

    case GI_TYPE_TAG_INTERFACE:
      {
        GIBaseInfo *iface = g_type_info_get_interface (type_info);
        GIInfoType kind = g_base_info_get_type (iface);

        /* Released with the call; most of the branches can signal.  */
        record_unwind_protect_ptr ((void (*) (void *)) g_base_info_unref,
                                   iface);
        switch (kind)
          {
          case GI_INFO_TYPE_OBJECT:
          case GI_INFO_TYPE_INTERFACE:
            {
              GObject *o = cmacs_gobject_unwrap (obj);

              if (o == NULL && !NILP (obj))
                cmacs_gi_bad_arg (c, i, "not a GObject");
              if (o != NULL)
                {
                  GType want = g_registered_type_info_get_g_type (
                    (GIRegisteredTypeInfo *) iface);
                  if (want != G_TYPE_NONE && want != G_TYPE_INVALID
                      && !g_type_is_a (G_OBJECT_TYPE (o), want))
                    cmacs_gi_signal ("%s: argument `%s' takes a %s, got a %s",
                                     c->label,
                                     g_base_info_get_name (
                                       (GIBaseInfo *) c->ai[i]),
                                     g_type_name (want),
                                     G_OBJECT_TYPE_NAME (o));
                }
              arg->v_pointer = o;
            }
            return;

          case GI_INFO_TYPE_ENUM:
            arg->v_int32 = cmacs_gi_enum_arg (obj, (GIEnumInfo *) iface);
            return;

          case GI_INFO_TYPE_FLAGS:
            arg->v_uint32 = cmacs_gi_flags_arg (obj, (GIEnumInfo *) iface);
            return;

          /* A struct parameter takes a wrapped boxed value (or nil),
             the same currency gi-method's own instance argument uses. */
          case GI_INFO_TYPE_STRUCT:
          case GI_INFO_TYPE_BOXED:
          case GI_INFO_TYPE_UNION:
            {
              CmacsBoxedValue *bv = cmacs_boxed_unwrap (obj);

              if (bv == NULL && !NILP (obj))
                cmacs_gi_bad_arg (c, i, "not a boxed value");
              if (type_info == c->ti[i]
                  && !g_type_info_is_pointer (type_info))
                cmacs_gi_bad_arg (c, i, "structs cannot be passed by value");
              if (bv != NULL)
                {
                  /* The callee trusts the layout; a Vector2 where a Color
                     goes is read as one.  */
                  GType want = g_registered_type_info_get_g_type (
                    (GIRegisteredTypeInfo *) iface);
                  if (want != G_TYPE_NONE && want != G_TYPE_INVALID
                      && !g_type_is_a (bv->type, want))
                    cmacs_gi_signal ("%s: argument `%s' takes a %s, got a %s",
                                     c->label,
                                     g_base_info_get_name (
                                       (GIBaseInfo *) c->ai[i]),
                                     g_type_name (want),
                                     g_type_name (bv->type));
                }
              arg->v_pointer = bv != NULL ? bv->data : NULL;
            }
            return;

          case GI_INFO_TYPE_CALLBACK:
            if (!NILP (obj) || !g_arg_info_may_be_null (c->ai[i]))
              cmacs_gi_bad_arg (c, i, "callbacks cannot be passed");
            arg->v_pointer = NULL;
            return;

          default:
            break;
          }
      }
      break;

    default:
      break;
    }

  cmacs_gi_bad_arg (c, i, "values of this type cannot be passed");
}

/* Make ARG, just marshalled from Lisp, the callee's to keep.

   cmacs_gi_lisp_to_arg lends the object or boxed value the wrapper
   holds.  An in-argument annotated `transfer full' is one the callee
   unrefs, or frees, when it is done -- so it dropped a reference the
   wrapper's finalizer drops again.  Called only once every argument has
   been marshalled, since that can signal and would leak the copies.
   (Strings and arrays are copies of our own already: `given'.)  */
static void
cmacs_gi_arg_give (GIArgument *arg, GITypeInfo *type_info)
{
  GIBaseInfo *iface;

  if (g_type_info_get_tag (type_info) != GI_TYPE_TAG_INTERFACE
      || arg->v_pointer == NULL)
    return;

  iface = g_type_info_get_interface (type_info);
  switch (g_base_info_get_type (iface))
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
          (GIRegisteredTypeInfo *) iface);
        if (gtype != G_TYPE_NONE && gtype != G_TYPE_INVALID
            && G_TYPE_IS_BOXED (gtype))
          arg->v_pointer = g_boxed_copy (gtype, arg->v_pointer);
      }
      break;

    default:
      break;
    }
  g_base_info_unref (iface);
}

static Lisp_Object cmacs_gi_arg_to_lisp (GIArgument *, GITypeInfo *,
                                         GITransfer);

/* The LEN elements at DATA, as a list; bytes as a unibyte string.  */
static Lisp_Object
cmacs_gi_elements_to_lisp (gpointer data, gsize len, GITypeInfo *element,
                           GITransfer transfer)
{
  gsize size = cmacs_gi_element_size (element);
  Lisp_Object result = Qnil;

  if (data == NULL || size == 0)
    return Qnil;
  if (g_type_info_get_tag (element) == GI_TYPE_TAG_UINT8)
    return make_unibyte_string (data, (ptrdiff_t) len);

  for (gsize k = 0; k < len; k++)
    {
      GIArgument one;

      memset (&one, 0, sizeof one);
      memcpy (&one, (gchar *) data + k * size, size);
      result = Fcons (cmacs_gi_arg_to_lisp (&one, element, transfer),
                      result);
    }
  return Fnreverse (result);
}

/* Whether the elements of a GList or GPtrArray are pointers this file
   can convert, rather than integers stored in one.  */
static gboolean
cmacs_gi_pointer_element (GITypeInfo *element)
{
  GITypeTag tag = g_type_info_get_tag (element);
  gboolean ok = tag == GI_TYPE_TAG_UTF8 || tag == GI_TYPE_TAG_FILENAME;

  if (tag == GI_TYPE_TAG_INTERFACE)
    {
      GIBaseInfo *iface = g_type_info_get_interface (element);
      GIInfoType kind = g_base_info_get_type (iface);

      ok = kind != GI_INFO_TYPE_ENUM && kind != GI_INFO_TYPE_FLAGS;
      g_base_info_unref (iface);
    }
  return ok;
}

/* Convert the array ARG holds.  LEN is what its length argument said, or
   -1 when it has none.  */
static Lisp_Object
cmacs_gi_array_to_lisp (GIArgument *arg, GITypeInfo *type_info,
                        GITransfer transfer, gssize len)
{
  GITypeInfo *element = g_type_info_get_param_type (type_info, 0);
  /* The elements go away with the array only when it owns them.  */
  GITransfer each = transfer == GI_TRANSFER_EVERYTHING
    ? GI_TRANSFER_EVERYTHING : GI_TRANSFER_NOTHING;
  Lisp_Object result = Qnil;

  if (arg->v_pointer != NULL)
    switch (g_type_info_get_array_type (type_info))
      {
      case GI_ARRAY_TYPE_C:
        if (len < 0)
          len = g_type_info_get_array_fixed_size (type_info);
        if (len < 0 && g_type_info_is_zero_terminated (type_info))
          {
            gsize size = cmacs_gi_element_size (element);
            static const guint64 zero = 0;

            if (size > 0)
              for (len = 0;
                   memcmp ((gchar *) arg->v_pointer + (gsize) len * size,
                           &zero, size) != 0;)
                len++;
          }
        if (len >= 0)
          result = cmacs_gi_elements_to_lisp (arg->v_pointer, (gsize) len,
                                              element, each);
        if (transfer != GI_TRANSFER_NOTHING)
          g_free (arg->v_pointer);
        break;

      case GI_ARRAY_TYPE_PTR_ARRAY:
        {
          GPtrArray *a = arg->v_pointer;

          /* Its own free function has the elements.  */
          if (cmacs_gi_pointer_element (element))
            for (guint k = a->len; k > 0; k--)
              {
                GIArgument one;

                one.v_pointer = g_ptr_array_index (a, k - 1);
                result = Fcons (cmacs_gi_arg_to_lisp (&one, element,
                                                      GI_TRANSFER_NOTHING),
                                result);
              }
          if (transfer != GI_TRANSFER_NOTHING)
            g_ptr_array_unref (a);
        }
        break;

      default:
        break;
      }
  g_base_info_unref ((GIBaseInfo *) element);
  return result;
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
            GObject *obj = arg->v_pointer;

            /* Not everything GI calls an object is a GObject (GParamSpec
               is not), and only those can be wrapped. */
            if (!G_IS_OBJECT (obj))
              {
                g_base_info_unref (iface_info);
                return Qnil;
              }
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

    case GI_TYPE_TAG_ARRAY:
      return cmacs_gi_array_to_lisp (arg, type_info, transfer, -1);

    case GI_TYPE_TAG_GLIST:
    case GI_TYPE_TAG_GSLIST:
      {
        GITypeInfo *element = g_type_info_get_param_type (type_info, 0);
        gboolean pointers = cmacs_gi_pointer_element (element);
        Lisp_Object result = Qnil;

        /* GList and GSList start alike: the data, then the next.  */
        for (GSList *l = arg->v_pointer; l != NULL && pointers; l = l->next)
          {
            GIArgument one;

            one.v_pointer = tag == GI_TYPE_TAG_GLIST
              ? ((GList *) (void *) l)->data : l->data;
            result = Fcons (cmacs_gi_arg_to_lisp (&one, element,
                                                  owned
                                                  ? GI_TRANSFER_EVERYTHING
                                                  : GI_TRANSFER_NOTHING),
                            result);
          }
        if (transfer != GI_TRANSFER_NOTHING)
          {
            if (tag == GI_TYPE_TAG_GLIST)
              g_list_free (arg->v_pointer);
            else
              g_slist_free (arg->v_pointer);
          }
        g_base_info_unref ((GIBaseInfo *) element);
        return Fnreverse (result);
      }

    default:
      return Qnil;
    }
}

/* ──────────────────────────────────────────────────────────────────── */
/* Finding what to call                                                */
/* ──────────────────────────────────────────────────────────────────── */

/* Where the typelibs of the libraries inside this executable are.

   libregnum and graylib are linked into Emacs whole, but the typelibs
   their own builds make name liblibregnum.so.0 and libgraylib.so.0.  GI
   then opens those: normally they are not there and every function "could
   not be located", and if one ever is, a second libregnum registers its
   types over ours.  So the build makes typelibs that name no library
   (admin/cmacs-gi-typelibs.sh), which GI takes to mean the running
   program, and these directories go in front of GI_TYPELIB_PATH and the
   system's.  The build tree's is the one beside the executable, so an
   installed Emacs never looks at the tree it was built in.  */
static void
cmacs_gi_add_typelib_path (void)
{
  static bool done;

  if (done)
    return;
  done = true;

#ifdef CMACS_GI_TYPELIBDIR
  g_irepository_prepend_search_path (CMACS_GI_TYPELIBDIR);
#endif
  if (STRINGP (Vinvocation_directory))
    {
      gchar *dir = g_build_filename (SSDATA (Vinvocation_directory),
                                     "cmacs-typelibs", NULL);
      if (g_file_test (dir, G_FILE_TEST_IS_DIR))
        g_irepository_prepend_search_path (dir);
      g_free (dir);
    }
}

/* The repository, with NAMESPACE loaded, or signal.  */
static GIRepository *
cmacs_gi_repository (const char *namespace)
{
  GIRepository *repo = g_irepository_get_default ();

  if (!g_irepository_is_registered (repo, namespace, NULL))
    {
      GError *err = NULL;

      cmacs_gi_add_typelib_path ();
      if (g_irepository_require (repo, namespace, NULL, 0, &err) == NULL)
        {
          Lisp_Object msg = build_string (err->message);
          g_error_free (err);
          xsignal1 (Qgi_error, msg);
        }
    }
  return repo;
}

/* The function NAME of the type INFO itself, not of its parents.  */
static GIFunctionInfo *
cmacs_gi_type_function (GIBaseInfo *info, const char *name)
{
  switch (g_base_info_get_type (info))
    {
    case GI_INFO_TYPE_OBJECT:
      return g_object_info_find_method ((GIObjectInfo *) info, name);
    case GI_INFO_TYPE_INTERFACE:
      return g_interface_info_find_method ((GIInterfaceInfo *) info, name);
    case GI_INFO_TYPE_STRUCT:
    case GI_INFO_TYPE_BOXED:
      return g_struct_info_find_method ((GIStructInfo *) info, name);
    case GI_INFO_TYPE_UNION:
      return g_union_info_find_method ((GIUnionInfo *) info, name);
    case GI_INFO_TYPE_ENUM:
    case GI_INFO_TYPE_FLAGS:
      for (gint i = 0; i < g_enum_info_get_n_methods ((GIEnumInfo *) info);
           i++)
        {
          GIFunctionInfo *f = g_enum_info_get_method ((GIEnumInfo *) info, i);
          if (strcmp (g_base_info_get_name ((GIBaseInfo *) f), name) == 0)
            return f;
          g_base_info_unref ((GIBaseInfo *) f);
        }
      return NULL;
    default:
      return NULL;
    }
}

/* NAMESPACE.NAME, where NAME is a function's or, for a constructor or any
   other function of a type, "Type.function".  NULL when there is none.
   Signals only for a namespace that cannot be loaded.  */
static GIFunctionInfo *
cmacs_gi_find_function (const char *namespace, const char *name)
{
  GIRepository *repo = cmacs_gi_repository (namespace);
  const char *dot = strchr (name, '.');
  gchar *type_name = dot ? g_strndup (name, (gsize) (dot - name)) : NULL;
  GIBaseInfo *info
    = g_irepository_find_by_name (repo, namespace, dot ? type_name : name);
  GIFunctionInfo *func = NULL;

  g_free (type_name);
  if (info == NULL)
    return NULL;
  if (dot != NULL)
    func = cmacs_gi_type_function (info, dot + 1);
  else if (g_base_info_get_type (info) == GI_INFO_TYPE_FUNCTION)
    return (GIFunctionInfo *) info;
  g_base_info_unref (info);
  return func;
}

/* What the loaded typelibs know about GTYPE itself, or NULL.  */
static GIBaseInfo *
cmacs_gi_type_info (GType gtype)
{
  GIRepository *repo = g_irepository_get_default ();
  const char *type_name = g_type_name (gtype);
  GIBaseInfo *base = NULL;
  gchar **loaded = g_irepository_get_loaded_namespaces (repo);

  for (gint i = 0; loaded[i] != NULL && base == NULL; i++)
    {
      const char *ns = loaded[i];
      size_t ns_len = strlen (ns);
      const char *short_name = type_name;
      const gchar *c_prefix = g_irepository_get_c_prefix (repo, ns);

      /* Strip the namespace's C prefix ("GtkButton" → "Button"); the
         typelib's own c:prefix first, since Gio/GLib/GObject use "G"
         rather than their namespace name, then the namespace name, with
         or without version digits ("WebKit2" → "WebKit"). */
      if (c_prefix != NULL && *c_prefix != '\0'
          && strncmp (type_name, c_prefix, strlen (c_prefix)) == 0)
        short_name = type_name + strlen (c_prefix);
      else if (strncmp (type_name, ns, ns_len) == 0)
        short_name = type_name + ns_len;
      else
        {
          size_t base_len = ns_len;
          while (base_len > 0
                 && ns[base_len - 1] >= '0' && ns[base_len - 1] <= '9')
            base_len--;
          if (base_len > 0 && base_len < ns_len
              && strncmp (type_name, ns, base_len) == 0)
            short_name = type_name + base_len;
        }

      base = g_irepository_find_by_name (repo, ns, short_name);
      /* "Object" is in more namespaces than one, and GObject's typelib has
         an empty stand-in for each of GLib's boxed types. */
      if (base != NULL
          && (!GI_IS_REGISTERED_TYPE_INFO (base)
              || g_registered_type_info_get_g_type (
                   (GIRegisteredTypeInfo *) base) != gtype
              || g_base_info_get_type (base) == GI_INFO_TYPE_BOXED))
        g_clear_pointer (&base, g_base_info_unref);
    }
  g_strfreev (loaded);

  /* Fallback: resolve via GType when the C type prefix differs from the
     GI namespace name (e.g. JSCValue → JavaScriptCore.Value). */
  if (base == NULL)
    base = g_irepository_find_by_gtype (repo, gtype);
  return base;
}

/* Method NAME of GTYPE, of its parents or of its interfaces.  *KNOWN says
   whether GTYPE itself is in a loaded typelib.  Often it is not: GLocalFile,
   a class made in C here, or one whose namespace nobody loaded yet.  */
static GIFunctionInfo *
cmacs_gi_find_method (GType gtype, const char *name, bool *known)
{
  GIFunctionInfo *func = NULL;
  GType *ifaces;
  guint n;

  *known = false;
  for (GType t = gtype; t != 0 && func == NULL; t = g_type_parent (t))
    {
      GIBaseInfo *info = cmacs_gi_type_info (t);
      if (info != NULL)
        {
          *known = *known || t == gtype;
          func = cmacs_gi_type_function (info, name);
          g_base_info_unref (info);
        }
    }
  if (func != NULL)
    return func;

  ifaces = g_type_interfaces (gtype, &n);
  for (guint i = 0; i < n && func == NULL; i++)
    {
      GIBaseInfo *info = cmacs_gi_type_info (ifaces[i]);
      if (info != NULL)
        {
          func = cmacs_gi_type_function (info, name);
          g_base_info_unref (info);
        }
    }
  g_free (ifaces);
  return func;
}

/* ──────────────────────────────────────────────────────────────────── */
/* Calling it                                                          */
/* ──────────────────────────────────────────────────────────────────── */

/* Whether INFO, the type of a parameter, is a struct or a union.  */
static gboolean
cmacs_gi_is_struct (GITypeInfo *type_info, gsize *size)
{
  GIBaseInfo *iface;
  gboolean ok = FALSE;

  if (g_type_info_get_tag (type_info) != GI_TYPE_TAG_INTERFACE)
    return FALSE;
  iface = g_type_info_get_interface (type_info);
  switch (g_base_info_get_type (iface))
    {
    case GI_INFO_TYPE_STRUCT:
    case GI_INFO_TYPE_BOXED:
      *size = g_struct_info_get_size ((GIStructInfo *) iface);
      ok = TRUE;
      break;
    case GI_INFO_TYPE_UNION:
      *size = g_union_info_get_size ((GIUnionInfo *) iface);
      ok = TRUE;
      break;
    default:
      break;
    }
  g_base_info_unref (iface);
  return ok;
}

/* Prepare the place argument I of C, which goes out only, is written to.  */
static void
cmacs_gi_prepare_out (CmacsGiCall *c, gint i)
{
  GITypeInfo *ti = c->ti[i];
  gboolean ours = g_arg_info_is_caller_allocates (c->ai[i]);
  gsize size = 0;

  if (g_type_info_get_tag (ti) == GI_TYPE_TAG_ARRAY)
    {
      gint fixed = g_type_info_get_array_fixed_size (ti);
      gint length = g_type_info_get_array_length (ti);

      if (g_type_info_get_array_type (ti) != GI_ARRAY_TYPE_C)
        {
          if (ours)
            cmacs_gi_bad_arg (c, i, "arrays of this kind cannot be filled in");
        }
      else if (ours)
        {
          GITypeInfo *element = g_type_info_get_param_type (ti, 0);

          size = cmacs_gi_element_size (element);
          g_base_info_unref ((GIBaseInfo *) element);
          if (fixed < 0 && length >= 0 && length < c->n
              && c->dir[length] == GI_DIRECTION_IN)
            {
              gsize n = cmacs_gi_get_length (&c->slot[length], c->ti[length]);
              if (n > (1 << 24))
                cmacs_gi_bad_arg (c, i, "that many elements are too many");
              fixed = (gint) n;
            }
          if (fixed < 0 || size == 0)
            cmacs_gi_bad_arg (c, i, "the introspection data does not say how"
                              " much memory this array needs");
          size *= (gsize) fixed;
          /* Never empty, so that NULL still means "not wanted".  */
          size = MAX (size, 1);
        }
      else if (fixed >= 0)
        /* Meant as `the callee allocates', but what C usually means by a
           parameter annotated so is an array of the caller's, and that
           would be written over our pointer.  */
        cmacs_gi_bad_arg (c, i, "the introspection data does not say who"
                          " allocates this array");
    }
  else if (ours)
    {
      if (!cmacs_gi_is_struct (ti, &size) || size == 0)
        cmacs_gi_bad_arg (c, i, "a value of this type cannot be filled in");
    }

  if (size > 0)
    {
      c->slot[i].v_pointer = g_malloc0 (size);
      g_ptr_array_add (c->mine, c->slot[i].v_pointer);
    }
}

/* What the call left in argument I of C.  */
static Lisp_Object
cmacs_gi_out_to_lisp (CmacsGiCall *c, gint i)
{
  GITypeInfo *ti = c->ti[i];
  GIArgument *arg = &c->slot[i];
  GITransfer transfer = g_arg_info_get_ownership_transfer (c->ai[i]);
  gboolean ours = (c->dir[i] == GI_DIRECTION_OUT
                   && g_arg_info_is_caller_allocates (c->ai[i]));

  if (g_type_info_get_tag (ti) == GI_TYPE_TAG_ARRAY)
    {
      gint length = g_type_info_get_array_length (ti);
      gssize len = -1;

      if (length >= 0 && length < c->n)
        len = (gssize) cmacs_gi_get_length (&c->slot[length], c->ti[length]);
      /* The memory of one of ours is the call's, not the array's.  */
      return cmacs_gi_array_to_lisp (arg, ti,
                                     ours ? GI_TRANSFER_NOTHING : transfer,
                                     len);
    }

  if (ours)
    {
      GIBaseInfo *iface = g_type_info_get_interface (ti);
      GType gtype = g_registered_type_info_get_g_type (
        (GIRegisteredTypeInfo *) iface);
      Lisp_Object result = Qnil;

      if (gtype == G_TYPE_VALUE)
        {
          GValue *v = arg->v_pointer;
          if (G_VALUE_TYPE (v) != 0)
            {
              result = cmacs_gvalue_to_lisp (v);
              g_value_unset (v);
            }
        }
      else if (gtype != G_TYPE_NONE && gtype != G_TYPE_INVALID
               && G_TYPE_IS_BOXED (gtype))
        result = cmacs_boxed_wrap (gtype, arg->v_pointer);
      g_base_info_unref (iface);
      return result;
    }

  return cmacs_gi_arg_to_lisp (arg, ti, transfer);
}

/* Say what C would have taken: SEEN arguments are not enough.  */
static AVOID
cmacs_gi_too_few (CmacsGiCall *c, bool method, ptrdiff_t seen)
{
  GString *names = g_string_new (method ? "SELF" : NULL);
  Lisp_Object msg;

  for (gint i = 0; i < c->n; i++)
    if (c->lisp[i] >= 0)
      g_string_append_printf (names, "%s%s", names->len > 0 ? " " : "",
                              g_base_info_get_name (
                                (GIBaseInfo *) c->ai[i]));
  g_string_prepend (names, " takes (");
  g_string_prepend (names, c->label);
  g_string_append_printf (names, "), got %td argument%s", seen,
                          seen == 1 ? "" : "s");
  msg = build_string (names->str);
  g_string_free (names, TRUE);
  xsignal1 (Qgi_error, msg);
}

/* Call FUNC, which this takes over, named LABEL in messages.  INSTANCE is
   the wrapped object or boxed value a method works on; Qunbound takes it
   from ARGS.  Returns the function's value, or with out arguments:

     no value, one out argument     that argument
     otherwise                      a list of the value, if there is one,
                                    and the out arguments in order

   The lengths of arrays are neither asked for nor returned.  */
static Lisp_Object
cmacs_gi_invoke (GIFunctionInfo *func, const char *label,
                 Lisp_Object instance, ptrdiff_t nargs, Lisp_Object *args)
{
  specpdl_ref count = SPECPDL_INDEX ();
  GICallableInfo *callable = (GICallableInfo *) func;
  CmacsGiCall *c = g_new0 (CmacsGiCall, 1);
  gint n = g_callable_info_get_n_args (callable);
  ptrdiff_t given = nargs;
  gboolean method = g_callable_info_is_method (callable);
  GITypeInfo *ret_type;
  gint ret_length = -1, n_in = 0, n_out = 0, n_visible = 0, n_values = 0;
  GIArgument retval;
  GError *err = NULL;
  Lisp_Object result = Qnil, value = Qnil;
  bool has_value;
  gpointer self = NULL;
  gboolean ok;

  c->func = func;
  c->n = n;
  c->label = g_strdup (label);
  c->ai = g_new0 (GIArgInfo *, n);
  c->ti = g_new0 (GITypeInfo *, n);
  c->dir = g_new0 (GIDirection, n);
  c->hidden = g_new0 (gint, n);
  c->slot = g_new0 (GIArgument, n);
  c->lisp = g_new0 (gint, n);
  c->in = g_new0 (GIArgument, n + 1);
  c->out = g_new0 (GIArgument, n + 1);
  c->mine = g_ptr_array_new_with_free_func (g_free);
  c->given = g_ptr_array_new_with_free_func (g_free);
  record_unwind_protect_ptr (cmacs_gi_call_free, c);

  for (gint i = 0; i < n; i++)
    {
      c->ai[i] = g_callable_info_get_arg (callable, i);
      c->ti[i] = g_arg_info_get_type (c->ai[i]);
      c->dir[i] = g_arg_info_get_direction (c->ai[i]);
    }
  ret_type = g_callable_info_get_return_type (callable);
  record_unwind_protect_ptr ((void (*) (void *)) g_base_info_unref, ret_type);

  /* A length that goes the same way as its array is the array's.  */
  for (gint i = 0; i < n; i++)
    if (g_type_info_get_tag (c->ti[i]) == GI_TYPE_TAG_ARRAY)
      {
        gint l = g_type_info_get_array_length (c->ti[i]);
        if (l >= 0 && l < n && c->dir[l] == c->dir[i]
            && c->dir[i] != GI_DIRECTION_INOUT)
          c->hidden[l] = 1;
      }
  if (g_type_info_get_tag (ret_type) == GI_TYPE_TAG_ARRAY)
    {
      ret_length = g_type_info_get_array_length (ret_type);
      if (ret_length >= n)
        ret_length = -1;
      if (ret_length >= 0 && c->dir[ret_length] == GI_DIRECTION_OUT)
        c->hidden[ret_length] = 1;
    }
  for (gint i = 0; i < n; i++)
    c->lisp[i] = (c->dir[i] != GI_DIRECTION_OUT && !c->hidden[i]
                  ? n_visible++ : -1);

  /* The instance.  Its type is checked like any argument's: C code casts
     it and goes on.  */
  if (method)
    {
      GIBaseInfo *owner = g_base_info_get_container ((GIBaseInfo *) func);
      GType want = GI_IS_REGISTERED_TYPE_INFO (owner)
        ? g_registered_type_info_get_g_type ((GIRegisteredTypeInfo *) owner)
        : G_TYPE_INVALID;
      GObject *obj;
      CmacsBoxedValue *bv;
      GType have;

      if (BASE_EQ (instance, Qunbound))
        {
          if (nargs < 1)
            cmacs_gi_too_few (c, true, given);
          instance = args[0];
          nargs--, args++;
        }
      obj = cmacs_gobject_unwrap (instance);
      bv = obj == NULL ? cmacs_boxed_unwrap (instance) : NULL;
      if (obj == NULL && bv == NULL)
        cmacs_gi_signal ("%s: not a GObject or boxed value", label);
      have = obj != NULL ? G_OBJECT_TYPE (obj) : bv->type;
      if (want != G_TYPE_INVALID && want != G_TYPE_NONE
          && !g_type_is_a (have, want))
        cmacs_gi_signal ("%s: works on a %s, not on a %s", label,
                         g_type_name (want), g_type_name (have));
      self = obj != NULL ? (gpointer) obj : bv->data;
      c->in[n_in++].v_pointer = self;
    }

  /* Everything that goes in first: an array to be filled may take its
     size from an argument after it.  */
  for (gint i = 0; i < n; i++)
    if (c->lisp[i] >= 0)
      {
        GITypeTag tag = g_type_info_get_tag (c->ti[i]);

        if (c->lisp[i] >= nargs)
          {
            /* What may be NULL may be left out at the end.  This also
               keeps callers working when an API grows such an argument,
               as WebKit2 4.1 did with world_name of
               register_script_message_handler. */
            if (g_arg_info_may_be_null (c->ai[i])
                || g_arg_info_is_optional (c->ai[i])
                || tag == GI_TYPE_TAG_VOID)
              continue;
            cmacs_gi_too_few (c, method, given);
          }
        if (c->dir[i] == GI_DIRECTION_INOUT)
          {
            /* Whether C has a T* or a T** here is not in the data, so
               only what is the same either way.  */
            gsize size;
            if (g_type_info_is_pointer (c->ti[i])
                || tag == GI_TYPE_TAG_ARRAY
                || cmacs_gi_is_struct (c->ti[i], &size))
              cmacs_gi_bad_arg (c, i, "only numbers can go both ways");
          }
        cmacs_gi_lisp_to_arg (c, i, args[c->lisp[i]], c->ti[i],
                              g_arg_info_get_ownership_transfer (c->ai[i]),
                              &c->slot[i]);
      }
  for (gint i = 0; i < n; i++)
    if (c->dir[i] == GI_DIRECTION_OUT)
      cmacs_gi_prepare_out (c, i);

  /* From here on nothing signals until the call is over.  */
  for (gint i = 0; i < n; i++)
    {
      if (c->dir[i] == GI_DIRECTION_IN)
        {
          if (g_arg_info_get_ownership_transfer (c->ai[i])
              == GI_TRANSFER_EVERYTHING)
            cmacs_gi_arg_give (&c->slot[i], c->ti[i]);
          c->in[n_in++] = c->slot[i];
          continue;
        }
      if (c->dir[i] == GI_DIRECTION_INOUT)
        c->in[n_in++].v_pointer = &c->slot[i];
      c->out[n_out++].v_pointer
        = (c->dir[i] == GI_DIRECTION_OUT
           && g_arg_info_is_caller_allocates (c->ai[i])
           ? c->slot[i].v_pointer : (gpointer) &c->slot[i]);
      if (!c->hidden[i])
        n_values++;
    }
  if (method
      && g_callable_info_get_instance_ownership_transfer (callable)
         == GI_TRANSFER_EVERYTHING)
    {
      /* A method can take its instance over as well.  */
      CmacsBoxedValue *bv = cmacs_boxed_unwrap (instance);
      if (bv == NULL)
        g_object_ref (self);
      else
        c->in[0].v_pointer = g_boxed_copy (bv->type, bv->data);
    }

  memset (&retval, 0, sizeof (retval));
  ok = g_function_info_invoke (func, c->in, n_in, c->out, n_out,
                               &retval, &err);

  /* The callee has these now -- unless it was never reached.  */
  if (ok || err == NULL || err->domain != G_INVOKE_ERROR)
    g_ptr_array_set_free_func (c->given, NULL);

  if (!ok)
    {
      Lisp_Object msg = build_string (err != NULL ? err->message
                                      : "the call failed");
      g_clear_error (&err);
      xsignal1 (Qgi_error, msg);
    }

  has_value = !(g_callable_info_skip_return (callable)
                || (g_type_info_get_tag (ret_type) == GI_TYPE_TAG_VOID
                    && !g_type_info_is_pointer (ret_type)));
  if (g_type_info_get_tag (ret_type) == GI_TYPE_TAG_ARRAY)
    value = cmacs_gi_array_to_lisp (
      &retval, ret_type, g_callable_info_get_caller_owns (callable),
      ret_length >= 0
      ? (gssize) cmacs_gi_get_length (&c->slot[ret_length],
                                      c->ti[ret_length])
      : -1);
  else
    value = cmacs_gi_arg_to_lisp (&retval, ret_type,
                                  g_callable_info_get_caller_owns (callable));

  if (n_values == 0)
    result = value;
  else
    {
      for (gint i = n - 1; i >= 0; i--)
        if (c->dir[i] != GI_DIRECTION_IN && !c->hidden[i])
          result = Fcons (cmacs_gi_out_to_lisp (c, i), result);
      if (has_value)
        result = Fcons (value, result);
      else if (n_values == 1)
        result = XCAR (result);
    }
  return unbind_to (count, result);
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
  cmacs_gi_add_typelib_path ();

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
NAMESPACE is a string (e.g., \"Gio\"); it is loaded if it is not yet, in
its newest version, so call `gi-require' first for another one.
FUNCTION is a string: the name of a function (\"content_type_guess\"), or
\"Type.function\" for a constructor or another function of an object, a
struct, an interface or an enumeration (\"File.new_for_path\").  With the
name of a method, the first of ARGS is what it works on.

ARGS are passed to the function.  An enumeration value is an integer or
the member's name as a symbol or string, with dashes or underscores; a
set of flags is an integer, a name, or a list of those.  An array is a
list or a vector, and its length is not an argument.  Arguments at the
end that may be NULL can be left out.

Without out arguments the function's value is returned.  With them, a
list: the value, if the function has one, and what came out, in order.
A single out argument of a function without a value is returned as it is.
usage: (gi-call NAMESPACE FUNCTION &rest ARGS) */)
  (ptrdiff_t nargs, Lisp_Object *args)
{
  GIFunctionInfo *func;
  gchar *label;
  specpdl_ref count = SPECPDL_INDEX ();

  if (nargs < 2)
    error ("gi-call requires at least NAMESPACE and FUNCTION");

  CHECK_STRING (args[0]);
  CHECK_STRING (args[1]);

  func = cmacs_gi_find_function (SSDATA (args[0]), SSDATA (args[1]));
  if (func == NULL)
    cmacs_gi_signal ("no function `%s' in %s%s", SSDATA (args[1]),
                     SSDATA (args[0]),
                     strchr (SSDATA (args[1]), '.') != NULL ? ""
                     : "; a constructor is \"Type.new\"");

  label = g_strdup_printf ("%s.%s", SSDATA (args[0]), SSDATA (args[1]));
  record_unwind_protect_ptr (g_free, label);
  return unbind_to (count, cmacs_gi_invoke (func, label, Qunbound,
                                            nargs - 2, args + 2));
}

DEFUN ("gi-method", Fgi_method, Sgi_method, 2, MANY, 0,
       doc: /* Call METHOD on a GObject or boxed type OBJECT via GI.
OBJECT is a wrapped GObject or boxed value.
METHOD is a string (method name): one of OBJECT's type, its parents or
its interfaces.
Remaining arguments are passed to the method, and values come back, as
with `gi-call'.
usage: (gi-method OBJECT METHOD &rest ARGS) */)
  (ptrdiff_t nargs, Lisp_Object *args)
{
  GObject *obj;
  CmacsBoxedValue *bv;
  GType gtype;
  GIFunctionInfo *func;
  gchar *label;
  bool known;
  specpdl_ref count = SPECPDL_INDEX ();

  if (nargs < 2)
    error ("gi-method requires at least OBJECT and METHOD");

  CHECK_STRING (args[1]);

  obj = cmacs_gobject_unwrap (args[0]);
  bv = (obj == NULL) ? cmacs_boxed_unwrap (args[0]) : NULL;

  if (obj == NULL && bv == NULL)
    error ("Not a GObject or boxed type");

  gtype = obj != NULL ? G_OBJECT_TYPE (obj) : bv->type;
  func = cmacs_gi_find_method (gtype, SSDATA (args[1]), &known);
  if (func == NULL)
    cmacs_gi_signal (known ? "no method `%2$s' on %1$s"
                     : "no method `%2$s' on %1$s, which is in no loaded GI"
                     " namespace; `gi-require' its own",
                     g_type_name (gtype), SSDATA (args[1]));

  label = g_strdup_printf ("%s.%s", g_type_name (gtype), SSDATA (args[1]));
  record_unwind_protect_ptr (g_free, label);
  return unbind_to (count, cmacs_gi_invoke (func, label, args[0],
                                            nargs - 2, args + 2));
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

  repo = cmacs_gi_repository (SSDATA (namespace));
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

  repo = cmacs_gi_repository (SSDATA (namespace));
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
FUNCTION is a name or \"Type.function\", as for `gi-call'.
Returns an alist with keys: name, args, return-type. */)
  (Lisp_Object namespace, Lisp_Object function)
{
  GIFunctionInfo *func_info;
  GICallableInfo *callable;
  gint n_args;
  gint i;
  Lisp_Object arg_list = Qnil;
  Lisp_Object result;

  CHECK_STRING (namespace);
  CHECK_STRING (function);

  func_info = cmacs_gi_find_function (SSDATA (namespace), SSDATA (function));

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

DEFUN ("gi-loaded-namespaces", Fgi_loaded_namespaces,
       Sgi_loaded_namespaces, 0, 0, 0,
       doc: /* Return the names of the GI namespaces loaded so far.
Loaded by `gi-require', by a call that named one, or because another
namespace needs it.  */)
  (void)
{
  gchar **loaded
    = g_irepository_get_loaded_namespaces (g_irepository_get_default ());
  Lisp_Object result = Qnil;

  for (gint i = 0; loaded != NULL && loaded[i] != NULL; i++)
    result = Fcons (build_string (loaded[i]), result);
  g_strfreev (loaded);
  return Fsort (1, &result);
}

/* (KEY NAME...) of the N things GET finds in INFO, in front of ALIST;
   ALIST as it is when there are none.  */
static Lisp_Object
cmacs_gi_describe_names (Lisp_Object alist, const char *key, GIBaseInfo *info,
                         gint n, GIBaseInfo *(*get) (GIBaseInfo *, gint))
{
  Lisp_Object names = Qnil;

  if (n <= 0)
    return alist;
  for (gint i = n - 1; i >= 0; i--)
    {
      GIBaseInfo *member = get (info, i);
      names = Fcons (build_string (g_base_info_get_name (member)), names);
      g_base_info_unref (member);
    }
  return Fcons (Fcons (intern (key), names), alist);
}

/* "Namespace.Name" of INFO.  */
static Lisp_Object
cmacs_gi_qualified_name (GIBaseInfo *info)
{
  gchar *name = g_strdup_printf ("%s.%s", g_base_info_get_namespace (info),
                                 g_base_info_get_name (info));
  Lisp_Object result = build_string (name);
  g_free (name);
  return result;
}

DEFUN ("gi-describe", Fgi_describe, Sgi_describe, 2, 2, 0,
       doc: /* Describe SYMBOL, a type or a function of the GI NAMESPACE.
NAMESPACE is loaded if it is not yet.  SYMBOL is a name in it ("File",
"content_type_guess"), or \"Type.function\", as for `gi-call'.
Return nil when there is no such thing, else an alist with `kind' ("object",
"interface", "struct", "union", "boxed", "enum", "flags", "function",
"callback", "constant", ...) and `name', and what applies to that kind:

  (args (NAME . TYPE)...), (return-type . TYPE)  of a function
  (members (NAME . VALUE)...)                    of an enum or flags
  (parent . NAME), (interfaces NAME...)          of an object
  (properties NAME...), (signals NAME...), (methods NAME...),
  (fields NAME...)

A key with nothing to list is left out.  */)
  (Lisp_Object namespace, Lisp_Object symbol)
{
  GIRepository *repo;
  GIBaseInfo *info;
  GIInfoType type;
  Lisp_Object result = Qnil;

  CHECK_STRING (namespace);
  CHECK_STRING (symbol);

  repo = cmacs_gi_repository (SSDATA (namespace));
  info = strchr (SSDATA (symbol), '.') != NULL ? NULL
    : g_irepository_find_by_name (repo, SSDATA (namespace), SSDATA (symbol));
  if (info == NULL || g_base_info_get_type (info) == GI_INFO_TYPE_FUNCTION)
    {
      if (info != NULL)
        g_base_info_unref (info);
      result = Fgi_function_info (namespace, symbol);
      return NILP (result) ? Qnil
        : Fcons (Fcons (intern ("kind"), build_string ("function")), result);
    }

  /* From the last key to the first. */
  type = g_base_info_get_type (info);
  switch (type)
    {
    case GI_INFO_TYPE_OBJECT:
      {
        GIObjectInfo *parent = g_object_info_get_parent (info);

        result = cmacs_gi_describe_names (result, "fields", info,
                                          g_object_info_get_n_fields (info),
                                          g_object_info_get_field);
        result = cmacs_gi_describe_names (result, "methods", info,
                                          g_object_info_get_n_methods (info),
                                          g_object_info_get_method);
        result = cmacs_gi_describe_names (result, "signals", info,
                                          g_object_info_get_n_signals (info),
                                          g_object_info_get_signal);
        result = cmacs_gi_describe_names (result, "properties", info,
                                          g_object_info_get_n_properties (info),
                                          g_object_info_get_property);
        result = cmacs_gi_describe_names (result, "interfaces", info,
                                          g_object_info_get_n_interfaces (info),
                                          g_object_info_get_interface);
        if (parent != NULL)
          {
            result = Fcons (Fcons (intern ("parent"),
                                   cmacs_gi_qualified_name (parent)), result);
            g_base_info_unref (parent);
          }
      }
      break;
    case GI_INFO_TYPE_INTERFACE:
      result = cmacs_gi_describe_names (result, "methods", info,
                                        g_interface_info_get_n_methods (info),
                                        g_interface_info_get_method);
      result = cmacs_gi_describe_names (result, "signals", info,
                                        g_interface_info_get_n_signals (info),
                                        g_interface_info_get_signal);
      result
        = cmacs_gi_describe_names (result, "properties", info,
                                   g_interface_info_get_n_properties (info),
                                   g_interface_info_get_property);
      break;
    case GI_INFO_TYPE_STRUCT:
    case GI_INFO_TYPE_BOXED:
      result = cmacs_gi_describe_names (result, "fields", info,
                                        g_struct_info_get_n_fields (info),
                                        g_struct_info_get_field);
      result = cmacs_gi_describe_names (result, "methods", info,
                                        g_struct_info_get_n_methods (info),
                                        g_struct_info_get_method);
      break;
    case GI_INFO_TYPE_UNION:
      result = cmacs_gi_describe_names (result, "fields", info,
                                        g_union_info_get_n_fields (info),
                                        g_union_info_get_field);
      result = cmacs_gi_describe_names (result, "methods", info,
                                        g_union_info_get_n_methods (info),
                                        g_union_info_get_method);
      break;
    case GI_INFO_TYPE_ENUM:
    case GI_INFO_TYPE_FLAGS:
      {
        Lisp_Object members = Qnil;

        for (gint i = g_enum_info_get_n_values (info) - 1; i >= 0; i--)
          {
            GIValueInfo *vi = g_enum_info_get_value (info, i);
            members = Fcons (Fcons (build_string (g_base_info_get_name (vi)),
                                    make_int (g_value_info_get_value (vi))),
                             members);
            g_base_info_unref (vi);
          }
        result = cmacs_gi_describe_names (result, "methods", info,
                                          g_enum_info_get_n_methods (info),
                                          g_enum_info_get_method);
        result = Fcons (Fcons (intern ("members"), members), result);
      }
      break;
    default:
      break;
    }

  result = Fcons (Fcons (intern ("name"),
                         build_string (g_base_info_get_name (info))), result);
  result = Fcons (Fcons (intern ("kind"),
                         build_string (g_info_type_to_string (type))), result);
  g_base_info_unref (info);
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
  defsubr (&Sgi_loaded_namespaces);
  defsubr (&Sgi_describe);
}

#endif /* HAVE_CMACS_GI */
