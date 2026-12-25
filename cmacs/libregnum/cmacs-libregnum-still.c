/* cmacs-libregnum-still.c --- Path-traced still pictures (CPU only).
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Photoreal pictures through libregnum's LrgPathTracer: of a level, or of
 * CAD solids on a studio sweep.  Neither a window nor a GPU is used, so
 * this runs in a child Emacs without a display (cmacs-libregnum-still.el);
 * a render takes seconds to minutes and must never be on the editor's main
 * thread.  This TU sees <libregnum.h> and never lisp.h. */

#include <config.h>

#ifdef HAVE_CMACS_LIBREGNUM

#include "cmacs-libregnum-still.h"
#include <libregnum.h>
#include <math.h>
#include <string.h>

typedef struct
{
  char        *name;
  LrgMeshData *mesh;
  LrgMaterial *material;
  float        matrix[16];
} StillSolid;

struct CmacsStill
{
  LrgWorld3D *world;            /* a level, or NULL */
  LrgLevel   *level;
  char       *base_dir;
  GPtrArray  *solids;           /* of StillSolid */
};

static const float still_identity[16] =
  { 1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1 };

static void
still_solid_free (gpointer p)
{
  StillSolid *solid = p;

  g_free (solid->name);
  g_clear_pointer (&solid->mesh, lrg_mesh_data_free);
  g_clear_object (&solid->material);
  g_free (solid);
}

CmacsStill *
cmacs_still_new (void)
{
  CmacsStill *s = g_new0 (CmacsStill, 1);

  s->solids = g_ptr_array_new_with_free_func (still_solid_free);
  return s;
}

void
cmacs_still_free (CmacsStill *s)
{
  if (s == NULL)
    return;
  g_clear_object (&s->world);
  g_clear_object (&s->level);
  g_clear_pointer (&s->solids, g_ptr_array_unref);
  g_free (s->base_dir);
  g_free (s);
}

/* Hand ERR's message to *ERROR and return FALSE. */
static gboolean
still_fail (char **error, GError *err, const char *otherwise)
{
  if (error != NULL)
    *error = g_strdup (err != NULL ? err->message : otherwise);
  return FALSE;
}

/* ── Levels ────────────────────────────────────────────────────────── */

typedef struct
{
  gboolean    allow_native;
  const char *native;           /* the first compiled script seen */
} StillScripts;

/* Stop at a compiled script; take the others off.  Nothing here calls a
   script, but a component made for one loads it. */
static gboolean
still_check_node (LrgNode *node, gpointer data)
{
  StillScripts *check = data;
  LrgNodeVisual *visual = lrg_node_get_visual (node);
  GPtrArray *scripts = lrg_node_get_scripts (node);
  guint i;

  for (i = 0; scripts != NULL && i < scripts->len; i++)
    {
      LrgScriptBinding *binding = g_ptr_array_index (scripts, i);
      LrgScriptLanguage language = lrg_script_binding_get_language (binding);

      if (language == LRG_SCRIPT_LANGUAGE_NATIVE
          || language == LRG_SCRIPT_LANGUAGE_CRISPY)
        {
          const char *name = lrg_script_binding_get_script (binding);

          check->native = name != NULL ? name : "(unnamed)";
          if (!check->allow_native)
            return FALSE;
        }
    }
  if (!check->allow_native)
    while (scripts != NULL && scripts->len > 0)
      lrg_node_remove_script_at (node, 0);
  /* a picture is silent */
  if (visual != NULL
      && lrg_node_visual_get_kind (visual) == LRG_NODE_VISUAL_AUDIO_EMITTER)
    lrg_node_visual_set_kind (visual, LRG_NODE_VISUAL_NONE);
  return TRUE;
}

gboolean
cmacs_still_load_level (CmacsStill *s, const char *path,
                        const char *base_dir, gboolean allow_native,
                        char **error)
{
  g_autoptr (LrgLevelSerializer) serializer = lrg_level_serializer_new ();
  g_autoptr (GError) err = NULL;
  StillScripts check = { allow_native, NULL };

  /* the engine's registry makes the level's components */
  if (lrg_engine_get_registry (lrg_engine_get_default ()) == NULL
      && !lrg_engine_startup (lrg_engine_get_default (), &err))
    return still_fail (error, err, "the engine did not start");

  s->base_dir = base_dir != NULL ? g_strdup (base_dir)
                                 : g_path_get_dirname (path);
  s->level = lrg_level_serializer_load_from_file (serializer, path, &err);
  if (s->level == NULL)
    return still_fail (error, err, "cannot read the level");

  lrg_node_foreach (lrg_level_get_root (s->level), still_check_node, &check);
  if (check.native != NULL && !allow_native)
    {
      if (error != NULL)
        *error = g_strdup_printf ("The level runs compiled code (%s). "
                                  "Allow native scripts to render it",
                                  check.native);
      return FALSE;
    }
  lrg_level_set_audio_mixer (s->level, NULL);

  s->world = lrg_world3d_new ();
  if (!lrg_level_instantiate_3d_with_base_dir (s->level, s->world, NULL,
                                               s->base_dir, &err))
    return still_fail (error, err, "cannot build the level");
  return TRUE;
}

static gboolean
still_enum (GType type, const char *nick, gint *value, char **error)
{
  g_autoptr (GEnumClass) klass = g_type_class_ref (type);
  GEnumValue *v = g_enum_get_value_by_nick (klass, nick);

  if (v == NULL)
    {
      if (error != NULL)
        *error = g_strdup_printf ("There is no %s \"%s\"",
                                  type == LRG_TYPE_BACKDROP_SKY
                                  ? "sky" : "scenery", nick);
      return FALSE;
    }
  *value = v->value;
  return TRUE;
}

/* The backdrop the options ask for: the level's own with another hour, or
   a new one.  *BACKDROP stays NULL when they ask for none. */
static gboolean
still_backdrop (CmacsStill *s, const CmacsStillOptions *o,
                LrgBackdrop **backdrop, char **error)
{
  LrgEnvironment *environment;
  const char *sky_path;
  gint value;

  if (o->hour < 0.0 && o->sky == NULL && o->scenery == NULL)
    return TRUE;
  environment = s->level != NULL ? lrg_level_get_environment (s->level) : NULL;
  sky_path = environment != NULL ? lrg_environment_get_sky_path (environment)
                                 : NULL;
  if (sky_path != NULL && g_str_has_suffix (sky_path, ".backdrop.yaml"))
    {
      g_autofree char *full = g_path_is_absolute (sky_path)
        ? g_strdup (sky_path)
        : g_build_filename (s->base_dir, sky_path, NULL);

      *backdrop = lrg_backdrop_new_from_file (full, NULL);
    }
  if (*backdrop == NULL)
    *backdrop = lrg_backdrop_new (LRG_BACKDROP_SKY_CLOUDY,
                                  LRG_BACKDROP_SCENERY_MEADOW);
  if (o->sky != NULL)
    {
      if (!still_enum (LRG_TYPE_BACKDROP_SKY, o->sky, &value, error))
        return FALSE;
      lrg_backdrop_set_sky (*backdrop, (LrgBackdropSky) value);
      if (o->hour < 0.0)
        lrg_backdrop_set_time_of_day (*backdrop, LRG_BACKDROP_AUTO);
    }
  if (o->scenery != NULL)
    {
      if (!still_enum (LRG_TYPE_BACKDROP_SCENERY, o->scenery, &value, error))
        return FALSE;
      lrg_backdrop_set_scenery (*backdrop, (LrgBackdropScenery) value);
    }
  if (o->hour >= 0.0)
    lrg_backdrop_set_time_of_day (*backdrop, (gfloat) fmod (o->hour, 24.0));
  return TRUE;
}

/* The level's light that stands for the sun: the one the backdrop names,
   else its first directional one. */
static LrgLightComponent *
still_find_sun (CmacsStill *s, LrgBackdrop *backdrop)
{
  g_autofree char *name = NULL;
  g_autoptr (GPtrArray) lights = NULL;
  guint i;

  g_object_get (backdrop, "light", &name, NULL);
  if (name != NULL && *name != '\0')
    {
      LrgEntity3D *entity = lrg_world3d_find_by_name (s->world, name);
      LrgComponent *light = entity != NULL
        ? lrg_entity3d_get_component (entity, LRG_TYPE_LIGHT_COMPONENT)
        : NULL;

      if (light != NULL)
        return LRG_LIGHT_COMPONENT (light);
    }
  lights = lrg_world3d_get_components_of_type (s->world,
                                               LRG_TYPE_LIGHT_COMPONENT);
  for (i = 0; lights != NULL && i < lights->len; i++)
    {
      LrgLightComponent *light = g_ptr_array_index (lights, i);

      if (lrg_light_component_get_kind (light) == LRG_LIGHT3D_DIRECTIONAL)
        return light;
    }
  return NULL;
}

/* Let the rigs of CAMERA's entity (orbit, focus, ...) put it where it
   belongs: they do so as the world runs, and this one does not. */
static void
still_place_camera (CmacsStill *s, LrgCamera *camera)
{
  g_autoptr (GPtrArray) all = lrg_world3d_get_components_of_type
    (s->world, LRG_TYPE_CAMERA_COMPONENT);
  guint i;

  for (i = 0; all != NULL && i < all->len; i++)
    {
      LrgComponent *component = g_ptr_array_index (all, i);
      LrgCamera3D *own = lrg_camera_component_get_camera
        (LRG_CAMERA_COMPONENT (component));

      if ((gpointer) own == (gpointer) camera)
        {
          LrgEntity3D *entity = lrg_component_get_entity (component);

          if (entity != NULL)
            lrg_camera_rig_update_entity (entity, 0.0f);
          return;
        }
    }
}

static gboolean
still_level_shot (CmacsStill *s, const CmacsStillOptions *o,
                  LrgCameraShot *shot, char **error)
{
  int i;

  if (o->has_position)
    {
      lrg_camera_shot_init (shot, o->width, o->height);
      for (i = 0; i < 3; i++)
        {
          shot->view.position[i] = (gfloat) o->position[i];
          shot->view.target[i] = (gfloat) o->target[i];
        }
    }
  else if (o->camera != NULL)
    {
      LrgEntity3D *entity = lrg_world3d_find_by_path (s->world, o->camera);

      if (entity == NULL)
        entity = lrg_world3d_find_by_name (s->world, o->camera);
      if (entity != NULL)
        lrg_camera_rig_update_entity (entity, 0.0f);
      if (entity == NULL
          || !lrg_camera_shot_init_from_entity (shot, entity, o->width,
                                                o->height, 24.0f))
        {
          if (error != NULL)
            *error = g_strdup_printf ("The level has no camera \"%s\"",
                                      o->camera);
          return FALSE;
        }
    }
  else
    {
      LrgCamera *camera = lrg_world3d_get_active_camera (s->world);

      if (camera == NULL || !LRG_IS_CAMERA3D (camera))
        return still_fail (error, NULL, "The level has no camera: give a "
                           "position and a target");
      still_place_camera (s, camera);
      lrg_camera_shot_init_from_camera (shot, LRG_CAMERA3D (camera), o->width,
                                        o->height, 24.0f);
    }
  if (o->fov > 0.0)
    shot->view.fovy = (gfloat) o->fov;
  return TRUE;
}

static gboolean
still_setup_level (CmacsStill *s, const CmacsStillOptions *o,
                   LrgPathTracer *tracer, double *exposure, char **error)
{
  g_autoptr (LrgBackdrop) backdrop = NULL;
  g_autoptr (LrgEnvironment) sky = NULL;
  LrgLightComponent *sun = NULL;
  LrgCameraShot shot;

  if (!still_level_shot (s, o, &shot, error)
      || !still_backdrop (s, o, &backdrop, error))
    return FALSE;
  if (backdrop != NULL)
    {
      sun = still_find_sun (s, backdrop);
      if (sun != NULL)
        lrg_backdrop_apply_to_light (backdrop, sun);
    }

  lrg_path_tracer_set_base_dir (tracer, s->base_dir);
  /* the camera first: sprites turn to it */
  lrg_path_tracer_set_shot (tracer, &shot, NULL);
  lrg_path_tracer_add_world (tracer, s->world);
  lrg_path_tracer_set_shot (tracer, &shot, NULL);
  if (backdrop != NULL)
    {
      /* after the world, whose fog stays */
      /* The panorama goes all the way round and the picture shows a part
         of it; painting a large one takes half a minute. */
      sky = lrg_backdrop_create_environment (backdrop,
                                             o->width >= 1200 ? 4096
                                             : o->width >= 400 ? 2048 : 1024);
      if (sun == NULL)
        {
          LrgLight3DDesc light;

          lrg_backdrop_get_sun_light (backdrop, &light);
          lrg_path_tracer_add_light (tracer, &light, -1.0f);
        }
    }
  else if (lrg_world3d_get_environment (s->world) == NULL)
    {
      g_autoptr (LrgSkyDome) dome = lrg_sky_dome_new ();

      sky = lrg_environment_new ();
      lrg_environment_set_sky_source (sky, LRG_ENVIRONMENT_SKY_DOME);
      lrg_environment_set_sky_dome (sky, dome);
    }
  if (sky != NULL)
    lrg_path_tracer_set_environment (tracer, sky);
  *exposure = (double) shot.exposure;
  return TRUE;
}

/* ── Solids on a studio sweep ──────────────────────────────────────── */

gboolean
cmacs_still_add_solid (CmacsStill *s, const char *name, const float *vertices,
                       guint n_vertices, const guint32 *indices,
                       guint n_triangles, const float *matrix,
                       const CmacsStillMaterial *material, char **error)
{
  g_autoptr (GError) err = NULL;
  StillSolid *solid;
  LrgMeshData *mesh;
  LrgMaterial *m;

  mesh = lrg_mesh_data_new_from_triangles (vertices, (gsize) n_vertices * 3,
                                           indices, (gsize) n_triangles * 3,
                                           &err);
  if (mesh == NULL)
    return still_fail (error, err, "the solid has no usable mesh");
  /* Tessellated curves are smooth, machined edges are sharp. */
  lrg_mesh_data_compute_normals (mesh, 30.0f);

  m = lrg_material_new ();
  lrg_material_set_name (m, name);
  lrg_material_set_base_color (m, material->color[0], material->color[1],
                               material->color[2], 1.0f);
  lrg_material_set_metallic (m, material->metallic);
  lrg_material_set_roughness (m, material->roughness);
  if (material->clearcoat > 0.0f)
    {
      lrg_material_set_clearcoat (m, material->clearcoat);
      lrg_material_set_clearcoat_roughness (m, 0.08f);
    }
  if (material->transmission > 0.0f)
    {
      lrg_material_set_transmission (m, material->transmission);
      lrg_material_set_ior (m, 1.5f);
    }

  solid = g_new0 (StillSolid, 1);
  solid->name = g_strdup (name);
  solid->mesh = mesh;
  solid->material = m;
  memcpy (solid->matrix, matrix != NULL ? matrix : still_identity,
          sizeof solid->matrix);
  g_ptr_array_add (s->solids, solid);
  return TRUE;
}

/* The box around every solid where it stands, in CAD space. */
static gboolean
still_solids_bounds (CmacsStill *s, double lo[3], double hi[3])
{
  gboolean any = FALSE;
  guint i;
  gsize k, n;
  int axis;

  for (i = 0; i < s->solids->len; i++)
    {
      StillSolid *solid = g_ptr_array_index (s->solids, i);
      const float *m = solid->matrix;
      const gfloat *p = lrg_mesh_data_get_positions (solid->mesh, &n);

      for (k = 0; p != NULL && k + 2 < n; k += 3)
        for (axis = 0; axis < 3; axis++)
          {
            double v = (double) m[axis] * (double) p[k]
                       + (double) m[4 + axis] * (double) p[k + 1]
                       + (double) m[8 + axis] * (double) p[k + 2]
                       + (double) m[12 + axis];

            if (!any || v < lo[axis])
              lo[axis] = v;
            if (!any || v > hi[axis])
              hi[axis] = v;
            if (axis == 2)
              any = TRUE;
          }
    }
  return any;
}

/* OUT = A x B, column-major. */
static void
still_multiply (const float *a, const float *b, float *out)
{
  int r, c, k;

  for (c = 0; c < 4; c++)
    for (r = 0; r < 4; r++)
      {
        float sum = 0.0f;

        for (k = 0; k < 4; k++)
          sum += a[k * 4 + r] * b[c * 4 + k];
        out[c * 4 + r] = sum;
      }
}

/* CAD space (z up, the part's units) to a scene (y up): scaled by SCALE,
   with MIDDLE, a point in CAD space, at the origin. */
static void
still_cad_to_scene (double scale, const double middle[3], float *out)
{
  float f = (float) scale;
  float m[16] = { 0 };

  m[0] = f;                     /* x -> x */
  m[6] = -f;                    /* y -> -z */
  m[9] = f;                     /* z -> y */
  m[12] = (float) (-middle[0] * scale);
  m[13] = (float) (-middle[2] * scale);
  m[14] = (float) (middle[1] * scale);
  m[15] = 1.0f;
  memcpy (out, m, sizeof m);
}

/* A photographer's sweep: a floor that curves up into a wall behind the
   part, so there is a ground shadow and no horizon.  Local +Z faces the
   camera. */
static LrgMeshData *
still_sweep_new (void)
{
  enum { ARC = 24, POINTS = ARC + 3 };
  const float half = 60.0f, front = 40.0f, back = -9.0f, curve = 6.0f;
  float positions[POINTS * 2 * 3];
  guint32 indices[(POINTS - 1) * 6];
  LrgMeshData *mesh;
  int i;

  for (i = 0; i < POINTS; i++)
    {
      float y, z;

      if (i == 0)
        {
          y = 0.0f;
          z = front;
        }
      else if (i == POINTS - 1)
        {
          y = 60.0f;
          z = back - curve;
        }
      else
        {
          double a = (double) (i - 1) / ARC * G_PI / 2.0;

          y = curve * (float) (1.0 - cos (a));
          z = back - curve * (float) sin (a);
        }
      positions[i * 6 + 0] = -half;
      positions[i * 6 + 1] = y;
      positions[i * 6 + 2] = z;
      positions[i * 6 + 3] = half;
      positions[i * 6 + 4] = y;
      positions[i * 6 + 5] = z;
      if (i < POINTS - 1)
        {
          guint32 v = (guint32) i * 2;
          guint32 quad[6] = { v, v + 1, v + 3, v, v + 3, v + 2 };

          memcpy (indices + i * 6, quad, sizeof quad);
        }
    }
  mesh = lrg_mesh_data_new_from_triangles (positions, G_N_ELEMENTS (positions),
                                           indices, G_N_ELEMENTS (indices),
                                           NULL);
  if (mesh != NULL)
    lrg_mesh_data_compute_normals (mesh, 60.0f);
  return mesh;
}

/* A matrix that puts a light (shining along its own -Y) at POSITION,
   turned to the point AT. */
static void
still_aim (const double position[3], const double at[3], float *out)
{
  double y[3], x[3], z[3], n;
  int i;

  for (i = 0; i < 3; i++)
    y[i] = position[i] - at[i];
  n = sqrt (y[0] * y[0] + y[1] * y[1] + y[2] * y[2]);
  for (i = 0; i < 3; i++)
    y[i] /= n;
  /* x = up x y, never straight above here */
  x[0] = y[2];
  x[1] = 0.0;
  x[2] = -y[0];
  n = sqrt (x[0] * x[0] + x[2] * x[2]);
  x[0] /= n;
  x[2] /= n;
  z[0] = x[1] * y[2] - x[2] * y[1];
  z[1] = x[2] * y[0] - x[0] * y[2];
  z[2] = x[0] * y[1] - x[1] * y[0];
  for (i = 0; i < 3; i++)
    {
      out[i] = (float) x[i];
      out[4 + i] = (float) y[i];
      out[8 + i] = (float) z[i];
      out[12 + i] = (float) position[i];
    }
  out[3] = out[7] = out[11] = 0.0f;
  out[15] = 1.0f;
}

static gboolean
still_setup_solids (CmacsStill *s, const CmacsStillOptions *o,
                    LrgPathTracer *tracer, char **error)
{
  g_autoptr (LrgBackdrop) backdrop = NULL;
  g_autoptr (LrgEnvironment) environment = NULL;
  g_autoptr (LrgMeshData) sweep = NULL;
  g_autoptr (LrgMaterial) paper = lrg_material_new ();
  LrgCameraShot shot;
  double lo[3], hi[3], middle[3], size[3], radius, height, scale;
  double azimuth = o->azimuth * G_PI / 180.0;
  double elevation = o->elevation * G_PI / 180.0;
  double fov = o->fov > 0.0 ? o->fov : 24.0;
  double aspect = (double) o->width / o->height;
  double half, distance;
  double ahead[3], at[3];
  float to_scene[16], turn[16];
  gfloat radiance[3];
  guint i, id;
  int k;

  if (!still_solids_bounds (s, lo, hi))
    return still_fail (error, NULL, "there is nothing to render");
  for (k = 0; k < 3; k++)
    {
      middle[k] = (lo[k] + hi[k]) / 2.0;
      size[k] = hi[k] - lo[k];
    }
  radius = sqrt (size[0] * size[0] + size[1] * size[1] + size[2] * size[2])
           / 2.0;
  if (!(radius > 0.0))
    return still_fail (error, NULL, "the part has no size");

  /* Whatever its size, the part gets a radius of 1 and stands on the
     floor, a hair above it so that faces do not coincide. */
  scale = 1.0 / radius;
  height = size[2] * scale;
  middle[2] = lo[2] - 0.0005 * radius;
  still_cad_to_scene (scale, middle, to_scene);
  for (i = 0; i < s->solids->len; i++)
    {
      StillSolid *solid = g_ptr_array_index (s->solids, i);
      float matrix[16];

      still_multiply (to_scene, solid->matrix, matrix);
      id = lrg_path_tracer_add_mesh (tracer, solid->mesh);
      lrg_path_tracer_add_instance (tracer, id, G_OBJECT (solid->material),
                                    matrix, NULL);
    }

  /* AHEAD points from the part to the camera, on the floor.  CAD x is x
     and CAD y is -z: azimuth 0 looks from the front (-y). */
  ahead[0] = sin (azimuth);
  ahead[1] = 0.0;
  ahead[2] = cos (azimuth);

  sweep = still_sweep_new ();
  lrg_material_set_base_color (paper, 0.60f, 0.60f, 0.61f, 1.0f);
  lrg_material_set_roughness (paper, 0.85f);
  lrg_material_set_metallic (paper, 0.0f);
  memcpy (turn, still_identity, sizeof turn);
  turn[0] = (float) ahead[2];
  turn[2] = (float) -ahead[0];
  turn[8] = (float) ahead[0];
  turn[10] = (float) ahead[2];
  if (sweep != NULL)
    {
      id = lrg_path_tracer_add_mesh (tracer, sweep);
      lrg_path_tracer_add_instance (tracer, id, G_OBJECT (paper), turn, NULL);
    }

  /* The studio's softboxes give metal something to reflect; a large key
     light from the upper left makes the shadow. */
  backdrop = lrg_backdrop_new (LRG_BACKDROP_SKY_CLEAR,
                               LRG_BACKDROP_SCENERY_STUDIO);
  lrg_backdrop_set_sun_heading (backdrop, (gfloat) o->azimuth);
  /* fill light only: the key makes the shape and the shadow */
  lrg_backdrop_set_exposure (backdrop, -2.2f);
  environment = lrg_backdrop_create_environment (backdrop, 2048);
  lrg_path_tracer_set_environment (tracer, environment);
  at[0] = 0.0;
  at[1] = height / 2.0;
  at[2] = 0.0;
  for (k = 0; k < 2; k++)
    {
      /* key: left and high; rim: right, behind, weaker */
      double side = k == 0 ? -3.2 : 3.6, up = k == 0 ? 5.0 : 3.6;
      double toward = k == 0 ? 2.6 : -3.0, power = k == 0 ? 78.0 : 16.0;
      double position[3];
      float matrix[16];

      position[0] = side * ahead[2] + toward * ahead[0];
      position[1] = up;
      position[2] = -side * ahead[0] + toward * ahead[2];
      still_aim (position, at, matrix);
      radiance[0] = (gfloat) power;
      radiance[1] = (gfloat) (power * (k == 0 ? 0.97 : 1.0));
      radiance[2] = (gfloat) (power * (k == 0 ? 0.92 : 1.05));
      id = lrg_path_tracer_add_area_light (tracer,
                                           LRG_PATH_TRACER_AREA_RECTANGLE,
                                           matrix, 1.5f, 1.2f, radiance);
      lrg_path_tracer_set_instance_visibility
        (tracer, id, (LrgPathTracerVisibility)
                       (LRG_PATH_TRACER_VISIBLE_ALL
                        & ~LRG_PATH_TRACER_VISIBLE_CAMERA));
    }

  /* Metal beside metal throws rare, very bright paths: sparkle that takes
     thousands of samples to even out. */
  g_object_set (lrg_path_tracer_get_settings (tracer),
                "clamp-indirect", 2.5, NULL);

  /* A camera whose picture holds the sphere around the part. */
  half = fov * G_PI / 360.0;
  if (aspect < 1.0)
    half = atan (tan (half) * aspect);
  distance = 1.08 / sin (half);
  lrg_camera_shot_init (&shot, o->width, o->height);
  shot.view.fovy = (gfloat) fov;
  shot.view.target[0] = 0.0f;
  shot.view.target[1] = (gfloat) (height / 2.0);
  shot.view.target[2] = 0.0f;
  shot.view.position[0] = (gfloat) (distance * cos (elevation) * ahead[0]);
  shot.view.position[1] = (gfloat) (height / 2.0 + distance * sin (elevation));
  shot.view.position[2] = (gfloat) (distance * cos (elevation) * ahead[2]);
  if (o->orthographic)
    {
      shot.view.orthographic = TRUE;
      shot.view.ortho_height = (gfloat) (2.16 / MIN (aspect, 1.0));
    }
  lrg_path_tracer_set_shot (tracer, &shot, NULL);
  return TRUE;
}

/* ── Rendering ─────────────────────────────────────────────────────── */

typedef struct
{
  CmacsStillProgress func;
  gpointer           data;
} StillProgressData;

static void
still_on_progress (LrgPathTracer *tracer, gdouble fraction, guint samples,
                   StillProgressData *p)
{
  (void) tracer;
  p->func (fraction, samples, p->data);
}

gboolean
cmacs_still_render (CmacsStill *s, const CmacsStillOptions *o,
                    const char *output, CmacsStillProgress progress,
                    gpointer data, CmacsStillResult *result, char **error)
{
  g_autoptr (LrgPathTracer) tracer = lrg_path_tracer_new ();
  g_autoptr (GrlImage) image = NULL;
  g_autoptr (GError) err = NULL;
  StillProgressData p = { progress, data };
  double exposure = 0.0;

  g_object_set (lrg_path_tracer_get_settings (tracer),
                "width", (guint) o->width, "height", (guint) o->height,
                "samples", (guint) o->samples,
                "time-limit", o->time_limit,
                "threads", (guint) o->threads,
                "denoiser", LRG_PATH_TRACER_DENOISER_FINE, NULL);
  if (s->world != NULL
      ? !still_setup_level (s, o, tracer, &exposure, error)
      : !still_setup_solids (s, o, tracer, error))
    return FALSE;

  if (progress != NULL)
    {
      progress (0.0, 0, data);
      g_signal_connect (tracer, "progress", G_CALLBACK (still_on_progress),
                        &p);
    }
  if (!lrg_path_tracer_render (tracer, NULL, &err))
    return still_fail (error, err, "the render failed");
  /* the curve libregnum's own editor develops its stills with */
  image = lrg_path_tracer_to_image (tracer, LRG_TONEMAP_OPERATOR_ACES,
                                    (gfloat) (exposure + o->exposure));
  if (image == NULL || !grl_image_export (image, output))
    return still_fail (error, NULL, "cannot write the picture");
  if (result != NULL)
    {
      result->samples = lrg_path_tracer_get_samples (tracer);
      result->seconds = lrg_path_tracer_get_render_time (tracer);
      result->triangles = lrg_path_tracer_get_n_triangles (tracer);
      result->left_out = lrg_path_tracer_get_left_out (tracer);
    }
  return TRUE;
}

/* ── glTF ──────────────────────────────────────────────────────────── */

gboolean
cmacs_still_save_gltf (CmacsStill *s, const char *path, double units_per_meter,
                       char **error)
{
  g_autoptr (LrgGltfWriter) writer = lrg_gltf_writer_new ();
  g_autoptr (GError) err = NULL;
  const double origin[3] = { 0.0, 0.0, 0.0 };
  float to_scene[16];
  guint i;

  if (s->solids->len == 0)
    return still_fail (error, NULL, "there is nothing to export");
  still_cad_to_scene (1.0 / units_per_meter, origin, to_scene);
  for (i = 0; i < s->solids->len; i++)
    {
      StillSolid *solid = g_ptr_array_index (s->solids, i);
      float matrix[16];
      guint id;

      still_multiply (to_scene, solid->matrix, matrix);
      id = lrg_gltf_writer_add_mesh (writer, solid->name, solid->mesh, matrix);
      lrg_gltf_writer_set_material (writer, id, 0, solid->material);
    }
  if (!lrg_gltf_writer_save (writer, path, &err))
    return still_fail (error, err, "cannot write the model");
  return TRUE;
}

#endif /* HAVE_CMACS_LIBREGNUM */
