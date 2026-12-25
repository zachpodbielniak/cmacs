/* cmacs-libregnum-still-defuns.c --- Lisp half of the path-traced stills.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Sees lisp.h and, for the solids of a part, cad-glib (GLib types only);
 * never <libregnum.h>.  Rendering goes through the plain C API of
 * cmacs-libregnum-still.h and is only allowed in a batch Emacs: lisp/cmacs/
 * cmacs-libregnum-still.el starts one per picture. */

#include <config.h>

#ifdef HAVE_CMACS_LIBREGNUM

#include <signal.h>
#include <stdio.h>
#include <unistd.h>
#ifdef __linux__
# include <sys/prctl.h>
#endif

#include "lisp.h"
#include "coding.h"
#include "cmacs-libregnum.h"
#include "cmacs-libregnum-still.h"
#ifdef HAVE_CMACS_CAD
# include "../cad/cmacs-cad-internal.h"
#endif

static void
still_unwind (void *s)
{
  cmacs_still_free (s);
}

/* Signal with the g_malloc'd MESSAGE, which is freed. */
static AVOID
still_error (char *message)
{
  AUTO_STRING (unknown, "unknown error");
  Lisp_Object text = message != NULL ? build_string (message) : unknown;

  g_free (message);
  xsignal1 (Qerror, text);
}

static Lisp_Object
still_get (Lisp_Object spec, const char *key)
{
  return plist_get (spec, intern_c_string (key));
}

static double
still_number (Lisp_Object spec, const char *key, double otherwise)
{
  Lisp_Object v = still_get (spec, key);

  if (NILP (v))
    return otherwise;
  CHECK_NUMBER (v);
  return XFLOATINT (v);
}

/* The string KEY of SPEC, encoded, or NULL.  *KEEP roots it. */
static const char *
still_string (Lisp_Object spec, const char *key, Lisp_Object *keep)
{
  *keep = still_get (spec, key);
  if (NILP (*keep))
    return NULL;
  CHECK_STRING (*keep);
  *keep = ENCODE_UTF_8 (*keep);
  return SSDATA (*keep);
}

/* The list KEY of three numbers of SPEC into OUT; false when absent. */
static bool
still_vector (Lisp_Object spec, const char *key, double out[3])
{
  Lisp_Object v = still_get (spec, key);
  int i;

  if (NILP (v))
    return false;
  for (i = 0; i < 3; i++)
    {
      CHECK_CONS (v);
      CHECK_NUMBER (XCAR (v));
      out[i] = XFLOATINT (XCAR (v));
      v = XCDR (v);
    }
  return true;
}

#ifdef HAVE_CMACS_CAD

/* The material for the part NAME out of MATERIALS, an alist of name and
   plist.  An instance's own material is called OWN (or NULL) and looked up
   next; the entry t lists what every other part gets, by turns. */
static void
still_material (Lisp_Object materials, const char *name, const char *own,
                ptrdiff_t nth, CmacsStillMaterial *m)
{
  Lisp_Object entry = Fassoc (build_string (name), materials, Qnil);
  Lisp_Object plist, color;
  double rgb[3];
  int i;

  if (NILP (entry) && own != NULL)
    entry = Fassoc (Fdowncase (build_string (own)), materials, Qnil);
  if (NILP (entry))
    {
      entry = Fassq (Qt, materials);
      plist = CONSP (entry) ? XCDR (entry) : Qnil;
      if (CONSP (plist))
        plist = Fnth (make_fixnum (nth % list_length (plist)), plist);
    }
  else
    plist = XCDR (entry);
  m->color[0] = m->color[1] = m->color[2] = 0.6f;
  color = still_get (plist, ":color");
  if (!NILP (color) && still_vector (plist, ":color", rgb))
    for (i = 0; i < 3; i++)
      m->color[i] = (float) rgb[i];
  m->metallic = (float) still_number (plist, ":metallic", 0.0);
  m->roughness = (float) still_number (plist, ":roughness", 0.5);
  m->clearcoat = (float) still_number (plist, ":clearcoat", 0.0);
  m->transmission = (float) still_number (plist, ":transmission", 0.0);
}

/* Add SOLID to S as NAME, placed by BASIS as cad-glib gives it (the X, Y
   and Z basis vectors and the translation) or NULL. */
static void
still_add_cad (CmacsStill *s, CadSolid *solid, const char *name,
               const char *own, const double *basis, Lisp_Object materials, ptrdiff_t nth)
{
  GError *gerror = NULL;
  char *message = NULL;
  CmacsStillMaterial material;
  CadMesh *mesh;
  float m[16] = { 0 };
  bool ok;
  int r, c;

  still_material (materials, name, own, nth, &material);
  mesh = cad_solid_tessellate (solid, NULL, &gerror);
  if (mesh == NULL)
    cmacs_cad_signal (gerror);
  if (basis != NULL)
    {
      for (r = 0; r < 3; r++)
        {
          for (c = 0; c < 3; c++)
            m[c * 4 + r] = (float) basis[c * 3 + r];
          m[12 + r] = (float) basis[9 + r];
        }
      m[15] = 1.0f;
    }
  ok = cmacs_still_add_solid (s, name, mesh->vertices, mesh->n_vertices,
                              mesh->indices, mesh->n_triangles,
                              basis != NULL ? m : NULL, &material, &message);
  cad_mesh_free (mesh);
  if (!ok)
    still_error (message);
}

/* Every solid of the evaluated document SPEC names: an :assembly, one
   :part, or all parts there are. */
static void
still_add_document (CmacsStill *s, Lisp_Object spec)
{
  Lisp_Object path = still_get (spec, ":cad");
  Lisp_Object materials = still_get (spec, ":materials");
  Lisp_Object part_keep, assembly_keep;
  const char *part = still_string (spec, ":part", &part_keep);
  const char *assembly = still_string (spec, ":assembly", &assembly_keep);
  CadDocument *document;
  guint i;

  CHECK_STRING (path);
  document = cmacs_cad_doc_peek (SSDATA (ENCODE_FILE (path)));
  if (document == NULL)
    cmacs_cad_error_str ("no evaluated part (run cmacs-cad-eval first)");

  if (assembly != NULL)
    {
      CadAssembly *a = cad_document_get_assembly (document, assembly);
      GPtrArray *instances;

      if (a == NULL)
        cmacs_cad_error_str ("there is no assembly of that name");
      instances = cad_assembly_get_instances (a);
      for (i = 0; i < instances->len; i++)
        {
          CadAssemblyInstance *instance = g_ptr_array_index (instances, i);
          CadSolid *solid = cad_assembly_instance_get_solid (instance);
          const char *name = cad_assembly_instance_get_part_name (instance);
          const CadMaterial *own = cad_assembly_instance_get_material (instance);
          gdouble basis[12];

          cad_assembly_instance_get_transform (instance, basis);
          if (solid != NULL)
            still_add_cad (s, solid, name != NULL ? name : "part",
                           own != NULL ? own->name : NULL, basis,
                           materials, i);
        }
    }
  else
    {
      GPtrArray *names = cad_document_get_part_names (document);
      Lisp_Object list = Qnil;
      ptrdiff_t nth = 0;

      /* as Lisp, so a signal leaks nothing */
      for (i = names->len; i > 0; i--)
        list = Fcons (build_string (g_ptr_array_index (names, i - 1)), list);
      g_ptr_array_unref (names);
      FOR_EACH_TAIL (list)
        {
          const char *name = SSDATA (XCAR (list));
          CadSolid *solid;

          if (part != NULL && strcmp (part, name) != 0)
            continue;
          solid = cad_document_get_solid (document, name);
          if (solid != NULL)
            still_add_cad (s, solid, name, NULL, NULL, materials, nth++);
        }
      if (nth == 0)
        cmacs_cad_error_str (part != NULL ? "there is no part of that name"
                                          : "the file makes no part");
    }
}

#endif /* HAVE_CMACS_CAD */

/* One line per step on standard output, which the parent reads. */
static void
still_progress (double fraction, guint samples, void *data)
{
  (void) data;
  printf ("cmacs-still: progress %.4f %u\n", fraction, samples);
  fflush (stdout);
}

DEFUN ("cmacs-libregnum-still--render", Fcmacs_libregnum_still__render,
       Scmacs_libregnum_still__render, 1, 1, 0,
       doc: /* Path-trace the picture SPEC describes; return a plist about it.
Only in a batch Emacs, which it keeps busy until the picture is done.
Use `cmacs-libregnum-render-still' or `cmacs-cad-render-still'.  */)
  (Lisp_Object spec)
{
  specpdl_ref count = SPECPDL_INDEX ();
  CmacsStillOptions o = { 0 };
  CmacsStillResult result = { 0 };
  Lisp_Object level, output, base, camera_keep, sky_keep, scenery_keep;
  Lisp_Object left_out = Qnil;
  CmacsStill *s;
  char *message = NULL;
  int i;

  if (!noninteractive || !noninteractive1)
    error ("cmacs-libregnum-still--render is for a batch Emacs");

  o.width = (int) still_number (spec, ":width", 1280);
  o.height = (int) still_number (spec, ":height", 720);
  o.samples = (int) still_number (spec, ":samples", 64);
  o.time_limit = still_number (spec, ":time-limit", 0);
  o.threads = (int) still_number (spec, ":threads", 1);
  o.exposure = still_number (spec, ":exposure", 0);
  o.fov = still_number (spec, ":fov", 0);
  o.azimuth = still_number (spec, ":azimuth", 35);
  o.elevation = still_number (spec, ":elevation", 25);
  o.orthographic = !NILP (still_get (spec, ":orthographic"));
  o.hour = still_number (spec, ":hour", -1);
  o.camera = still_string (spec, ":camera", &camera_keep);
  o.sky = still_string (spec, ":sky", &sky_keep);
  o.scenery = still_string (spec, ":scenery", &scenery_keep);
  o.has_position = still_vector (spec, ":position", o.position);
  still_vector (spec, ":target", o.target);
  if (o.width < 16 || o.height < 16 || o.width > 8192 || o.height > 8192
      || o.samples < 1 || o.samples > 65536 || o.threads < 0
      || o.threads > 1024)
    error ("Size, samples or threads out of range");

  output = still_get (spec, ":output");
  CHECK_STRING (output);
  output = ENCODE_FILE (output);

  /* Behind everything the user does, and gone when the Emacs that asked
     is. */
  if (nice (10) == -1)
    errno = 0;
#ifdef __linux__
  prctl (PR_SET_PDEATHSIG, SIGTERM);
#endif

  s = cmacs_still_new ();
  record_unwind_protect_ptr (still_unwind, s);
  level = still_get (spec, ":level");
  if (!NILP (level))
    {
      CHECK_STRING (level);
      level = ENCODE_FILE (level);
      base = still_get (spec, ":base-dir");
      if (!NILP (base))
        {
          CHECK_STRING (base);
          base = ENCODE_FILE (base);
        }
      if (!cmacs_still_load_level (s, SSDATA (level),
                                   NILP (base) ? NULL : SSDATA (base),
                                   !NILP (still_get (spec, ":allow-native")),
                                   &message))
        still_error (message);
    }
  else
#ifdef HAVE_CMACS_CAD
    still_add_document (s, spec);
#else
    error ("This Emacs has no CAD");
#endif

  if (!cmacs_still_render (s, &o, SSDATA (output), still_progress, NULL,
                           &result, &message))
    still_error (message);
  for (i = 0; result.left_out != NULL && result.left_out[i] != NULL; i++)
    left_out = Fcons (build_string (result.left_out[i]), left_out);
  g_strfreev (result.left_out);
  return unbind_to (count,
                    CALLN (Flist, intern_c_string (":samples"),
                           make_fixnum (result.samples),
                           intern_c_string (":seconds"),
                           make_float (result.seconds),
                           intern_c_string (":triangles"),
                           make_int (result.triangles),
                           intern_c_string (":left-out"),
                           Fnreverse (left_out)));
}

#ifdef HAVE_CMACS_CAD
DEFUN ("cmacs-cad--save-gltf", Fcmacs_cad__save_gltf, Scmacs_cad__save_gltf,
       2, 2, 0,
       doc: /* Write solids of an evaluated CAD document to the file OUT.
OUT ends in .glb or .gltf.  SPEC is a plist: :cad PATH, optionally :part
or :assembly NAME, :materials and :units-per-meter (default 1000).
Use `cmacs-cad-export-gltf'.  */)
  (Lisp_Object spec, Lisp_Object out)
{
  specpdl_ref count = SPECPDL_INDEX ();
  double units = still_number (spec, ":units-per-meter", 1000);
  char *message = NULL;
  CmacsStill *s;

  CHECK_STRING (out);
  if (!(units > 0))
    error ("Units per metre must be positive");
  out = ENCODE_FILE (Fexpand_file_name (out, Qnil));
  s = cmacs_still_new ();
  record_unwind_protect_ptr (still_unwind, s);
  still_add_document (s, spec);
  if (!cmacs_still_save_gltf (s, SSDATA (out), units, &message))
    still_error (message);
  return unbind_to (count, Qt);
}
#endif

void
syms_of_cmacs_libregnum_still (void)
{
  defsubr (&Scmacs_libregnum_still__render);
#ifdef HAVE_CMACS_CAD
  defsubr (&Scmacs_cad__save_gltf);
#endif
}

#endif /* HAVE_CMACS_LIBREGNUM */
