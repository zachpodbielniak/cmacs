/* cmacs-libregnum-still.h --- Path-traced stills, plain C.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * No libregnum types here, so the TU that sees lisp.h can use it. */

#ifndef CMACS_LIBREGNUM_STILL_H
#define CMACS_LIBREGNUM_STILL_H

#include <config.h>

#ifdef HAVE_CMACS_LIBREGNUM

#include <glib.h>

/* One picture to be: a level, or solids placed one by one. */
typedef struct CmacsStill CmacsStill;

typedef struct
{
  float color[3];               /* linear RGB */
  float metallic;
  float roughness;
  float clearcoat;
  float transmission;           /* 1 = glass */
} CmacsStillMaterial;

typedef struct
{
  int    width, height;
  int    samples;
  double time_limit;            /* seconds, 0 = none */
  int    threads;               /* 0 = all cores */
  double exposure;              /* stops */

  /* The camera.  A level: a node's name, else a position and a target,
     else its active one.  Solids: the angles, degrees around and above. */
  const char *camera;
  gboolean has_position;
  double position[3], target[3];
  double fov;                   /* degrees, 0 = the usual one */
  double azimuth, elevation;
  gboolean orthographic;        /* solids only */

  /* The sky, all optional; any of them replaces the level's own. */
  double hour;                  /* 0 .. 24, negative = not given */
  const char *sky, *scenery;    /* names of LrgBackdropSky / -Scenery */
} CmacsStillOptions;

typedef struct
{
  guint    samples;
  double   seconds;
  guint64  triangles;
  char   **left_out;            /* what the picture does not show; owned */
} CmacsStillResult;

/* FRACTION 0 .. 1; called on the rendering thread. */
typedef void (*CmacsStillProgress) (double fraction, guint samples,
                                    gpointer data);

extern CmacsStill *cmacs_still_new (void);
extern void cmacs_still_free (CmacsStill *s);

/* Read the .rlevel file PATH.  A level with compiled scripts is refused
   unless ALLOW_NATIVE; other scripts are left out, as a still needs none. */
extern gboolean cmacs_still_load_level (CmacsStill *s, const char *path,
                                        const char *base_dir,
                                        gboolean allow_native, char **error);

/* Add a solid: 3 floats per vertex, 3 indices per triangle.  MATRIX is
   column-major, NULL for the identity.  CAD space: z is up. */
extern gboolean cmacs_still_add_solid (CmacsStill *s, const char *name,
                                       const float *vertices,
                                       guint n_vertices,
                                       const guint32 *indices,
                                       guint n_triangles,
                                       const float *matrix,
                                       const CmacsStillMaterial *material,
                                       char **error);

/* Render into the picture file OUTPUT.  Blocks for as long as it takes:
   for a process of its own. */
extern gboolean cmacs_still_render (CmacsStill *s,
                                    const CmacsStillOptions *options,
                                    const char *output,
                                    CmacsStillProgress progress,
                                    gpointer data, CmacsStillResult *result,
                                    char **error);

/* Write the solids to a .glb or .gltf file, y up, UNITS_PER_METER of the
   part's units in a metre (1000 for millimetres). */
extern gboolean cmacs_still_save_gltf (CmacsStill *s, const char *path,
                                       double units_per_meter, char **error);

#endif /* HAVE_CMACS_LIBREGNUM */
#endif /* CMACS_LIBREGNUM_STILL_H */
