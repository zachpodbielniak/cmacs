/* cmacs-gnuseye-globe.h --- plain-C render API for the GNU's Eye globe.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Implemented by cmacs-gnuseye-globe.c (the "render half"), which is the
 * ONLY gnuseye translation unit that includes <libregnum.h>/raylib.  This
 * header exposes the globe's drawing operations as plain C so the
 * lisp.h-side code (cmacs-gnuseye-defuns.c) can drive it without pulling
 * in the raylib `Color' typedef.  It mirrors cmacs-libregnum-scenes.h. */

#ifndef CMACS_GNUSEYE_GLOBE_H
#define CMACS_GNUSEYE_GLOBE_H

#include <config.h>

#ifdef HAVE_CMACS_GNUSEYE

#include <glib.h>
#include "cmacs-libregnum-render.h"   /* opaque CmacsLibregnumRenderCtx */

/* Marker visual kinds.  Must stay in sync with the Elisp kind table in
 * gnuseye.el (gnuseye-kind->code). */
typedef enum
{
  CMACS_GNUSEYE_MARKER_GENERIC = 0,
  CMACS_GNUSEYE_MARKER_SATELLITE,
  CMACS_GNUSEYE_MARKER_AIRCRAFT,
  CMACS_GNUSEYE_MARKER_SHIP,
  CMACS_GNUSEYE_MARKER_QUAKE,
  CMACS_GNUSEYE_MARKER_FIRE,
  CMACS_GNUSEYE_MARKER_LAUNCH,
  CMACS_GNUSEYE_MARKER_STORM,
  CMACS_GNUSEYE_MARKER_CAMERA,
  CMACS_GNUSEYE_MARKER_CITY,
  CMACS_GNUSEYE_N_MARKER_KINDS
} CmacsGnuseyeMarkerKind;

/* Build the persistent globe (textured Earth sphere) on render context R.
 * BASE_TEXTURE_PATH is an equirectangular image; NULL selects a built-in
 * procedural ocean/land fallback.  Idempotent (rebuilds if already built). */
extern gboolean cmacs_gnuseye_build (CmacsLibregnumRenderCtx *r,
                                     const char *base_texture_path);

/* True once the globe exists on R. */
extern gboolean cmacs_gnuseye_built_p (CmacsLibregnumRenderCtx *r);

/* The maps on the globe.  Each is a plain equirectangular image. */
typedef enum
{
  CMACS_GNUSEYE_MAP_DAY = 0,
  CMACS_GNUSEYE_MAP_NIGHT,      /* city lights */
  CMACS_GNUSEYE_MAP_CLOUDS,     /* brightness = cloud */
  CMACS_GNUSEYE_MAP_WEATHER,    /* the overlay channels'; not settable */
  CMACS_GNUSEYE_MAP_SKY,        /* stars, galactic coordinates */
  CMACS_GNUSEYE_N_MAPS,
  CMACS_GNUSEYE_MAP_RING = 16   /* Saturn's rings, a radial strip */
} CmacsGnuseyeMap;

/* Show the image at PATH as map WHICH; NULL takes the map off.  Decoding
 * happens on a worker thread and what was there stays until the new one is
 * ready.  FALSE when PATH is not an image. */
extern gboolean cmacs_gnuseye_globe_set_map (CmacsLibregnumRenderCtx *r,
                                             CmacsGnuseyeMap which,
                                             const char *path);
extern const char *cmacs_gnuseye_globe_get_map (CmacsLibregnumRenderCtx *r,
                                                CmacsGnuseyeMap which);
/* Maps still being decoded or uploaded. */
extern int cmacs_gnuseye_maps_pending (void);

/* How the globe is drawn.  0 turns a thing off, 1 is its normal strength. */
typedef struct
{
  float night_floor;            /* brightness of the unlit side, 0..1 */
  float city_lights;
  float clouds;                 /* opacity */
  float atmosphere;
  float stars;                  /* gain of the sky map */
  int   max_texture;            /* widest map kept in GL */
} CmacsGnuseyeAppearance;

extern void cmacs_gnuseye_get_appearance (CmacsGnuseyeAppearance *out);
extern void cmacs_gnuseye_set_appearance (CmacsLibregnumRenderCtx *r,
                                          const CmacsGnuseyeAppearance *look);

/* FN asks for a new frame of R: the render half cannot reach the view. */
extern void cmacs_gnuseye_set_redraw_func
                (void (*fn) (CmacsLibregnumRenderCtx *r));

/* Optional idle spin about the polar axis (degrees, absolute). */
extern void   cmacs_gnuseye_globe_set_spin (CmacsLibregnumRenderCtx *r,
                                            double deg);
extern double cmacs_gnuseye_globe_get_spin (CmacsLibregnumRenderCtx *r);

/* Per-frame marker set.  clear_markers drops all marker/arc drawables (the
 * persistent globe survives); add_marker places one and returns its pickable
 * node id (== cmacs_libregnum_render_ctx_add_node id), or -1.
 *
 *   KIND     CmacsGnuseyeMarkerKind
 *   LAT/LON  degrees;  ALT_M altitude above the sphere in metres
 *   HEADING  degrees clockwise from true north; < 0 == unoriented
 *   SCALE    marker size multiplier (1.0 nominal)
 *   RGBA     packed 0xRRGGBBAA colour
 *   ID/LABEL borrowed strings (ID becomes the node path, LABEL the name)
 *   LABEL_MODE  CmacsLibregnumLabelMode (never/selected/hover/always) */
extern void cmacs_gnuseye_clear_markers (CmacsLibregnumRenderCtx *r);
extern int  cmacs_gnuseye_add_marker (CmacsLibregnumRenderCtx *r,
                                      int kind, double lat, double lon,
                                      double alt_m, double heading,
                                      double scale, unsigned int rgba,
                                      const char *id, const char *label,
                                      int label_mode);

/* Persistent coastline/landmass overlay drawn in OUR lat/lon convention, so
 * it always aligns with the markers.  WIDTH is in pixels (<= 0: default);
 * FADE > 0 hides the line from farther away than that.  add appends one polyline (lat/lon
 * arrays, degrees) as a static drawable lifted just above the surface; clear
 * removes them all. */
extern void cmacs_gnuseye_add_coastline (CmacsLibregnumRenderCtx *r,
                                         const double *lats, const double *lons,
                                         int n, unsigned int rgba,
                                         double width, double fade);
extern void cmacs_gnuseye_clear_coastlines (CmacsLibregnumRenderCtx *r);

/* Country flag: a camera-facing billboard at (lat,lon) textured with the
 * image at FLAG_PATH (PNG), SIZE world units.  Shown only when zoomed in.
 * Returns 0 on success, -1 if the image failed to load. */
extern int  cmacs_gnuseye_add_flag (CmacsLibregnumRenderCtx *r,
                                    double lat, double lon,
                                    const char *flag_path, double size);
extern void cmacs_gnuseye_clear_flags (CmacsLibregnumRenderCtx *r);

/* Polyline arc following a sampled (lat,lon[,alt_m]) path (ALTS may be NULL
 * for a surface track).  For orbits, flight paths, ship wakes, cables. */
extern void cmacs_gnuseye_add_arc (CmacsLibregnumRenderCtx *r,
                                   const double *lats, const double *lons,
                                   const double *alts, int n,
                                   unsigned int rgba);

/* Point the orbit camera at (lat,lon) from RANGE world units out, at once.
 * (The flight there is a timer on the lisp.h side.) */
extern void cmacs_gnuseye_camera_goto (CmacsLibregnumRenderCtx *r,
                                       double lat, double lon, double range);

/* Ray-pick a view-local pixel (VX,VY) in a VW x VH viewport to the geographic
 * point under it: casts the camera ray through the pixel and intersects the
 * globe sphere, writing (lat,lon) in degrees.  Returns FALSE if the pixel is
 * off the globe (the ray misses the sphere).  Powers the measurement tool and
 * click-on-empty-globe. */
extern gboolean cmacs_gnuseye_screen_to_globe (CmacsLibregnumRenderCtx *r,
                                               double vx, double vy,
                                               int vw, int vh,
                                               double *out_lat, double *out_lon);

/* Projection mode: rebuild the background as the 3D globe sphere (FLAT false)
 * or a 2D equirectangular flat map (FLAT true), reposition the camera, and
 * make subsequent geography/markers project accordingly.  After calling, the
 * caller should reload the map overlay and re-render the markers. */
extern gboolean cmacs_gnuseye_set_projection (CmacsLibregnumRenderCtx *r,
                                              gboolean flat);
extern gboolean cmacs_gnuseye_flat_p (CmacsLibregnumRenderCtx *r);

/* Project (LAT,LON,ALT) to world XYZ in the current projection mode (sphere or
 * flat).  Exposed so the lisp.h-side label path projects consistently. */
extern void cmacs_gnuseye_project (double lat, double lon, double alt,
                                   double *x, double *y, double *z);

/* Textured celestial bodies: persistent positioned textured spheres, lit
 * from where the Sun is.  set_body upserts KEY -- a cheap move when the
 * model exists, else builds it, plain RGBA until the map at TEXTURE_PATH is
 * loaded (FALSE when that is not an image).  Saturn gets its rings and the
 * Sun its glow.  clear removes all.
 * convert_image_to_png converts any gdk-pixbuf-readable file (JPEG maps)
 * to PNG. */
extern gboolean cmacs_gnuseye_set_body (CmacsLibregnumRenderCtx *r,
                                        const char *key,
                                        double lat, double lon, double alt_m,
                                        double radius, unsigned int rgba,
                                        const char *texture_path);
extern void cmacs_gnuseye_clear_bodies (CmacsLibregnumRenderCtx *r);
extern gboolean cmacs_gnuseye_convert_image_to_png (const char *src,
                                                    const char *dst);

/* Day/night terminator: set the globe shader's sun direction.  set_direction
 * takes a world-space unit vector (gnuseye -Z winding); set_time computes the
 * real subsolar unit vector for Unix time UNIX_S and applies it.  No-op when
 * the globe was built without the lit shader. */
extern void cmacs_gnuseye_set_sun_direction (CmacsLibregnumRenderCtx *r,
                                             double x, double y, double z);
extern void cmacs_gnuseye_set_sun_time (CmacsLibregnumRenderCtx *r,
                                        double unix_s);

/* Where the Sun is drawn, in world units. */
extern void cmacs_gnuseye_sun_position (double out[3]);

/* Filled translucent polygon draped on the globe (alert zones, choropleth,
 * aurora, AOIs).  LATS/LONS are an equal-length ring of degrees (the closing
 * vertex may be omitted).  RGBA is packed 0xRRGGBBAA; a moderate alpha gives a
 * see-through wash.  When PERSISTENT, the fill survives marker rebuilds (use
 * for choropleth/aurora and clear with clear_polygons(r,TRUE)); otherwise it is
 * a per-tick fill cleared with the markers. */
extern void cmacs_gnuseye_add_polygon (CmacsLibregnumRenderCtx *r,
                                       const double *lats, const double *lons,
                                       int n, unsigned int rgba,
                                       gboolean persistent);
extern void cmacs_gnuseye_clear_polygons (CmacsLibregnumRenderCtx *r,
                                          gboolean persistent);

/* Any thread.  Check that SRC is a complete image, scale it to at most
 * MAX_W wide (0 = keep) and put it at DST -- JPEG or PNG by DST's name --
 * which appears whole or not at all.  On FALSE *ERROR_MSG says why. */
extern gboolean cmacs_gnuseye_install_image (const char *src, const char *dst,
                                             int max_w, gchar **error_msg);

#endif /* HAVE_CMACS_GNUSEYE */
#endif /* CMACS_GNUSEYE_GLOBE_H */
