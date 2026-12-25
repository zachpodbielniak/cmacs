/* cmacs-gnuseye-globe.c --- GNU's Eye render half: the globe itself.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Builds and updates the live globe: a persistent textured Earth sphere
 * (installed as the render context's background model so it survives the
 * per-tick marker rebuilds) with its atmosphere and star sky, the
 * textured celestial bodies, heading-oriented surface markers, and
 * polyline arcs (orbits / tracks / wakes).
 *
 * Every map is a plain equirectangular image and is sampled as one: the
 * fragment shaders turn the MODEL-SPACE position of the pixel into
 * latitude and longitude with the inverse of gnuseye_latlon_to_xyz.  The
 * mesh's own texture coordinates are not used at all.  (They are
 * par_shapes's -- poles on +-Z, axes swapped -- and maps used to be
 * resampled into them on the CPU, once, at 640x1280.)  Registration with
 * the markers and the coastlines is therefore exact at any map size.
 *
 * Translation-unit firewall: includes <libregnum.h> + the plain-C render
 * API (cmacs-libregnum-render.h), but NEVER lisp.h/frame.h/buffer.h, just
 * like the cmacs-libregnum-scene-*.c builders.  All globe state hangs off
 * the GrlModel as qdata so it is released automatically when the render
 * context frees its background model. */

#include <config.h>

#ifdef HAVE_CMACS_GNUSEYE

#include "cmacs-gnuseye-globe.h"
#include "cmacs-gnuseye-geomath.h"
#include "cmacs-libregnum-render.h"

#include <gdk-pixbuf/gdk-pixbuf.h>
#include <libregnum.h>
#include <raylib.h>
#include <glib.h>
#include <math.h>
#include <string.h>

#include "cmacs-gnuseye-render-internal.h"

/* ── Shaders ────────────────────────────────────────────────────────── */

#define ATMOS_THICK 0.13f       /* halo reach, in globe radii */

/* Shared by the globe, the bodies, the sky, the halo and the rings.  The
 * camera position comes out of the view matrix raylib uploads anyway, so
 * nothing needs a per-frame uniform.  Uniform and attribute names match
 * raylib's auto-detected defaults. */
static const char *s_vs =
  "#version 330\n"
  "in vec3 vertexPosition;\n"
  "uniform mat4 mvp;\n"
  "uniform mat4 matModel;\n"
  "uniform mat4 matView;\n"
  "out vec3 mPos;\n"
  "out vec3 wPos;\n"
  "flat out vec3 center;\n"
  "flat out vec3 camPos;\n"
  "void main(){\n"
  "  mPos = vertexPosition;\n"
  "  wPos = (matModel*vec4(vertexPosition,1.0)).xyz;\n"
  "  center = matModel[3].xyz;\n"
  "  camPos = -transpose(mat3(matView))*matView[3].xyz;\n"
  "  gl_Position = mvp*vec4(vertexPosition,1.0);\n"
  "}\n";

/* P is a unit model-space position.  The derivatives are worked out from
 * those of P, not of the angle: the angle jumps at the antimeridian, and
 * a derivative across that jump picks the smallest mip for one column of
 * pixels -- the classic seam. */
#define FS_EQUIRECT \
  "const float PI = 3.14159265358979;\n" \
  "void equirect(vec3 p, out vec2 uv, out vec2 dx, out vec2 dy){\n" \
  "  vec2 q = vec2(p.x,-p.z);\n" \
  "  float r2 = max(dot(q,q),1e-7), c = sqrt(r2);\n" \
  "  vec3 px = dFdx(p), py = dFdy(p);\n" \
  "  uv = vec2(atan(q.y,q.x)/(2.0*PI)+0.5, 0.5-asin(clamp(p.y,-1.0,1.0))/PI);\n" \
  "  dx = vec2((-q.x*px.z-q.y*px.x)/r2/(2.0*PI), -px.y/c/PI);\n" \
  "  dy = vec2((-q.x*py.z-q.y*py.x)/r2/(2.0*PI), -py.y/c/PI);\n" \
  "  dx = clamp(dx,-0.5,0.5); dy = clamp(dy,-0.5,0.5);\n" \
  "}\n"

/* Sky-blue by day, orange where the sun is low, nothing at night. */
#define FS_ATMOS \
  "vec3 atmosphere(float ndl){\n" \
  "  vec3 c = mix(vec3(1.0,0.42,0.16), vec3(0.34,0.60,1.0),\n" \
  "               smoothstep(-0.08,0.24,ndl));\n" \
  "  return c*smoothstep(-0.26,0.32,ndl);\n" \
  "}\n"

static const char *s_globe_fs =
  "#version 330\n"
  "in vec3 mPos;\n"
  "in vec3 wPos;\n"
  "flat in vec3 camPos;\n"
  "uniform mat4 matModel;\n"
  "uniform sampler2D texture0;\n"       /* day; alpha = open water */
  "uniform sampler2D texture1;\n"       /* city lights */
  "uniform sampler2D texture2;\n"       /* clouds */
  "uniform sampler2D texture3;\n"       /* weather, premultiplied */
  "uniform vec3 have;\n"                /* opacity of 1, 2, 3; 0 = absent */
  "uniform vec3 sunDir;\n"
  "uniform float nightFloor;\n"
  "uniform float atmos;\n"
  "uniform vec2 flatSize;\n"            /* > 0: the 2D map, that many units */
  "out vec4 finalColor;\n"
  FS_EQUIRECT FS_ATMOS
  "void main(){\n"
  "  vec2 uv, dx, dy;\n"
  "  vec3 N, V;\n"
  "  bool plane = flatSize.x > 0.0;\n"
  "  if (plane) {\n"
  "    uv = mPos.xz/flatSize+0.5;\n"
  "    dx = dFdx(uv); dy = dFdy(uv);\n"
  "    float lat = (0.5-uv.y)*PI, lon = (uv.x-0.5)*2.0*PI;\n"
  "    N = vec3(cos(lat)*cos(lon), sin(lat), -cos(lat)*sin(lon));\n"
  "    V = N;\n"
  "  } else {\n"
  "    vec3 p = normalize(mPos);\n"
  "    equirect(p, uv, dx, dy);\n"
  "    N = normalize(mat3(matModel)*p);\n"
  "    V = normalize(camPos-wPos);\n"
  "  }\n"
  "  vec3 S = normalize(sunDir);\n"
  "  float ndl = dot(N,S);\n"
  "  float lit = smoothstep(-0.12,0.26,ndl);\n"
  "  float dusk = exp(-pow((ndl-0.02)/0.11,2.0));\n"

  "  vec4 day = textureGrad(texture0,uv,dx,dy);\n"
  "  float water = day.a;\n"
  /* The day map's ocean is one flat, light blue; make it water. */
  "  vec3 base = mix(day.rgb, day.rgb*vec3(0.33,0.58,0.70), water);\n"
  "  vec3 sunny = base*(0.80+0.30*max(ndl,0.0));\n"
  /* Moonlight: cool, less colour, and the sea less black than by day. */
  "  vec3 m = mix(day.rgb,base,0.55);\n"
  "  vec3 dark = mix(vec3(dot(m,vec3(0.30,0.59,0.11))),m,0.6)\n"
  "              *vec3(0.64,0.78,1.12)*nightFloor;\n"
  "  vec3 c = mix(dark,sunny,lit);\n"
  "  c *= mix(vec3(1.0), vec3(1.22,0.90,0.68), dusk*0.55*atmos);\n"

  "  float cloud = 0.0;\n"
  "  if (have.y > 0.0)\n"
  "    cloud = smoothstep(0.10,0.95,textureGrad(texture2,uv,dx,dy).r)*have.y;\n"
  "  if (have.x > 0.0) {\n"
  "    vec3 l = max(textureGrad(texture1,uv,dx,dy).rgb-vec3(0.11,0.11,0.13),0.0);\n"
  "    float dim = 1.0-smoothstep(-0.20,0.06,ndl);\n"
  "    c += l*vec3(1.55,1.30,1.0)*have.x*dim*(1.0-0.6*cloud);\n"
  "  }\n"
  "  if (!plane) {\n"
  "    float h = max(dot(N,normalize(S+V)),0.0);\n"
  "    float s = pow(h,420.0)*0.42+pow(h,50.0)*0.13;\n"
  "    c += vec3(1.0,0.93,0.80)*s*water*lit*(1.0-cloud);\n"
  "  }\n"
  "  vec3 cc = mix(vec3(0.27,0.34,0.48)*nightFloor, vec3(0.78+0.26*max(ndl,0.0)), lit);\n"
  "  cc *= mix(vec3(1.0), vec3(1.25,0.84,0.62), dusk*0.6);\n"
  "  c = mix(c, cc, cloud*mix(0.55,1.0,lit));\n"

  "  if (have.z > 0.0) {\n"
  /* A cubic B-spline from four linear samples.  Radar is coarse, and
   * linear filtering alone turns its cells into visible stairs. */
  "    vec2 ts = vec2(textureSize(texture3,0)), at = uv*ts-0.5;\n"
  "    vec2 f = fract(at), i = at-f, g = 1.0-f;\n"
  "    vec2 w0 = g*g*g/6.0, w1 = 2.0/3.0-0.5*f*f*(2.0-f);\n"
  "    vec2 w3 = f*f*f/6.0, w2 = 1.0-w0-w1-w3;\n"
  "    vec2 a = w0+w1, b = w2+w3;\n"
  "    vec2 lo = (i-0.5+w1/a)/ts, hi = (i+1.5+w3/b)/ts;\n"
  "    vec4 w = (textureLod(texture3,lo,0.0)*a.x*a.y\n"
  "              +textureLod(texture3,vec2(hi.x,lo.y),0.0)*b.x*a.y\n"
  "              +textureLod(texture3,vec2(lo.x,hi.y),0.0)*a.x*b.y\n"
  "              +textureLod(texture3,hi,0.0)*b.x*b.y)*have.z;\n"
  "    c = c*(1.0-w.a)+w.rgb*mix(0.70,1.0,lit);\n"
  "  }\n"
  "  if (!plane) {\n"
  "    float f = pow(1.0-clamp(dot(N,V),0.0,1.0),2.6)*atmos;\n"
  "    c = mix(c, atmosphere(ndl), min(f*0.62,0.78)*smoothstep(-0.26,0.2,ndl));\n"
  /* A trace on the dark limb, or the night side has no edge. */
  "    c += vec3(0.035,0.065,0.13)*f;\n"
  "  }\n"
  "  finalColor = vec4(min(c,vec3(1.0)),1.0);\n"
  "}\n";

/* The Moon, the planets and the Sun. */
static const char *s_body_fs =
  "#version 330\n"
  "in vec3 mPos;\n"
  "in vec3 wPos;\n"
  "flat in vec3 center;\n"
  "flat in vec3 camPos;\n"
  "uniform sampler2D texture0;\n"
  "uniform vec4 plain;\n"               /* colour without a map; a = use it */
  "uniform vec3 sunPos;\n"
  "uniform vec4 rim;\n"                 /* haze colour, strength */
  "uniform float star;\n"               /* 1 for the Sun: shines itself */
  "uniform float nightFloor;\n"
  "out vec4 finalColor;\n"
  FS_EQUIRECT
  "void main(){\n"
  "  vec2 uv, dx, dy;\n"
  "  vec3 N = normalize(mPos);\n"
  "  equirect(N, uv, dx, dy);\n"
  "  vec3 V = normalize(camPos-wPos);\n"
  "  float mu = clamp(dot(N,V),0.0,1.0);\n"
  "  vec3 c = mix(textureGrad(texture0,uv,dx,dy).rgb, plain.rgb, plain.a);\n"
  "  if (star > 0.5) {\n"
  "    c = c*mix(0.72,1.22,sqrt(mu))+vec3(0.16,0.09,0.0)*mu;\n"
  "  } else {\n"
  "    float ndl = dot(N,normalize(sunPos-center));\n"
  "    float lit = smoothstep(-0.05,0.10,ndl)*(0.30+0.78*pow(max(ndl,0.0),0.7));\n"
  "    float f = pow(1.0-mu,3.0)*rim.a;\n"
  "    c = c*(nightFloor+lit*(1.0-0.6*nightFloor));\n"
  "    c = mix(c, rim.rgb*(0.5*nightFloor+lit), f);\n"
  "  }\n"
  "  finalColor = vec4(min(c,vec3(1.0)),1.0);\n"
  "}\n";

/* The glow outside a sphere's edge.  The shell is only something to
 * rasterise: what a pixel gets depends on how near its ray passes the
 * sphere.  Back faces, so it is still there with the camera inside, and
 * the sphere itself covers the middle through the depth test. */
static const char *s_halo_fs =
  "#version 330\n"
  "in vec3 wPos;\n"
  "flat in vec3 center;\n"
  "flat in vec3 camPos;\n"
  "uniform vec3 sunDir;\n"
  "uniform vec2 size;\n"                /* radius, reach in radii */
  "uniform vec4 glow;\n"                /* a > 0: this colour, no day/night */
  "uniform float atmos;\n"
  "out vec4 finalColor;\n"
  FS_ATMOS
  "void main(){\n"
  "  if (gl_FrontFacing) discard;\n"
  "  vec3 o = camPos-center, d = normalize(wPos-camPos);\n"
  "  float t = -dot(o,d);\n"
  "  if (t < 0.0) discard;\n"
  "  vec3 q = o+d*t;\n"
  "  float h = (length(q)-size.x)/(size.x*size.y);\n"
  "  if (h > 1.0 || h < -0.12) discard;\n"
  "  h = max(h,0.0);\n"
  "  vec3 c;\n"
  "  if (glow.a > 0.0)\n"
  "    c = glow.rgb*glow.a*(exp(-h*5.0)*0.75+exp(-h*16.0)*0.6);\n"
  "  else {\n"
  "    float ndl = dot(normalize(q),normalize(sunDir));\n"
  "    c = (atmosphere(ndl)*(exp(-h*13.0)*0.46+exp(-h*3.8)*0.20)\n"
  "         + vec3(0.03,0.06,0.13)*exp(-h*9.0))*atmos;\n"
  "  }\n"
  "  finalColor = vec4(c*(1.0-h)*(1.0-h),1.0);\n"
  "}\n";

/* The star map is in galactic coordinates, printed mirrored in latitude
 * (checked against Orion and the Magellanic Clouds).  gal? are the
 * galactic axes in world space, so the sky stands where it does now over
 * the turning Earth. */
static const char *s_sky_fs =
  "#version 330\n"
  "in vec3 mPos;\n"
  "uniform sampler2D texture0;\n"
  "uniform vec3 galX;\n"
  "uniform vec3 galY;\n"
  "uniform vec3 galZ;\n"
  "uniform float gain;\n"
  "out vec4 finalColor;\n"
  FS_EQUIRECT
  "void main(){\n"
  "  vec3 d = normalize(mPos);\n"
  "  vec3 g = vec3(dot(d,galX),dot(d,galZ),-dot(d,galY));\n"
  "  vec2 uv, dx, dy;\n"
  "  equirect(g, uv, dx, dy);\n"
  "  vec3 c = textureGrad(texture0,1.0-uv,-dx,-dy).rgb;\n"
  "  c = c*gain*(1.0+1.2*c)+vec3(0.010,0.012,0.022);\n"
  "  finalColor = vec4(min(c,vec3(1.0)),1.0);\n"
  "}\n";

/* Saturn's rings, and the planet's shadow across them. */
static const char *s_ring_fs =
  "#version 330\n"
  "in vec3 mPos;\n"
  "in vec3 wPos;\n"
  "flat in vec3 center;\n"
  "uniform sampler2D texture0;\n"
  "uniform vec3 sunPos;\n"
  "uniform vec3 span;\n"                /* planet, inner, outer radius */
  "out vec4 finalColor;\n"
  "void main(){\n"
  "  float u = (length(mPos)-span.y)/(span.z-span.y);\n"
  "  vec4 c = texture(texture0,vec2(clamp(u,0.0,1.0),0.5));\n"
  "  vec3 S = normalize(sunPos-center), q = wPos-center;\n"
  "  float along = dot(q,S), off = length(q-S*along);\n"
  "  float shade = along < 0.0 ? smoothstep(span.x*0.97,span.x*1.03,off) : 1.0;\n"
  "  finalColor = vec4(c.rgb*mix(0.10,1.12,shade),c.a);\n"
  "}\n";

/* ── State ──────────────────────────────────────────────────────────── */

/* Last sun unit direction, and sidereal angle, shared by the globe, the
 * celestial bodies and the sky. */
static float s_sun_dir[3] = { 0.90f, 0.25f, -0.35f };
static double s_gmst_deg = 0.0;

/* The Sun marker's distance: the chart is linear at 290 units per AU
 * (cmacs-gnuseye-celestial-shell-alt). */
#define SUN_DISTANCE 290.0f

static CmacsGnuseyeAppearance s_look =
  { 0.34f, 1.0f, 0.38f, 1.0f, 1.5f, 4096 };

/* The process-wide redraw request, set by the lisp.h side. */
static void (*s_request_redraw) (CmacsLibregnumRenderCtx *r);

static gchar *s_ring_path;

typedef struct
{
  CmacsLibregnumRenderCtx *r;   /* borrowed: it owns the model that owns us */
  GrlModel  *model;             /* borrowed, likewise */
  GrlShader *shader, *sky_shader, *halo_shader;
  GrlModel  *sky_model;         /* borrowed from the ctx */
  CmacsGnuseyeTex *map[CMACS_GNUSEYE_N_MAPS];
  float      weather_alpha;     /* 0 = no weather */
  double     spin;              /* current spin (degrees) */
  gboolean   flat;              /* 2D flat-map projection (XZ plane) */
} GnuseyeGlobe;

/* A textured celestial body, qdata of its model. */
typedef struct
{
  CmacsLibregnumRenderCtx *r;
  GrlModel  *model;             /* borrowed: it owns us */
  GrlShader *shader;
  CmacsGnuseyeTex *tex;
} GnuseyeBody;

/* Process-level flat-map flag.  gnuseye drives a single globe (the
 * `cmacs-gnuseye-buffer' singleton), so a file static is sufficient and lets
 * the coordinate wrapper stay parameter-free at the many marker/coastline/
 * polygon call sites.  Set by cmacs_gnuseye_set_projection. */
static gboolean s_flat_mode = FALSE;

/* Project (lat,lon,alt) to world space in the current projection mode:
 * the globe sphere, or the equirectangular flat map. */
static void
gxyz (double lat, double lon, double alt, double *x, double *y, double *z)
{
  if (s_flat_mode) gnuseye_latlon_to_flat (lat, lon, alt, x, y, z);
  else             gnuseye_latlon_to_xyz  (lat, lon, alt, x, y, z);
}

static void
gnuseye_globe_free (gpointer p)
{
  GnuseyeGlobe *g = p;
  int i;

  if (!g) return;
  for (i = 0; i < CMACS_GNUSEYE_N_MAPS; i++)
    {
      /* The next globe may have taken it over already. */
      cmacs_gnuseye_tex_forget (g->map[i], g);
      cmacs_gnuseye_tex_unref (g->map[i]);
    }
  g_clear_object (&g->shader);
  g_clear_object (&g->sky_shader);
  g_clear_object (&g->halo_shader);
  g_free (g);
}

static GnuseyeGlobe *
globe_state (CmacsLibregnumRenderCtx *r)
{
  GrlModel *m = r ? cmacs_libregnum_render_ctx_get_background_model (r)
                  : NULL;
  return m ? g_object_get_data (G_OBJECT (m), "gnuseye-globe") : NULL;
}

void
cmacs_gnuseye_set_redraw_func (void (*fn) (CmacsLibregnumRenderCtx *r))
{
  s_request_redraw = fn;
}

static void
request_redraw (CmacsLibregnumRenderCtx *r)
{
  if (s_request_redraw) s_request_redraw (r);
}

/* ── Uniforms ───────────────────────────────────────────────────────── */

static void
set_f (GrlShader *sh, const char *name, float a)
{
  gint loc = sh ? grl_shader_get_location (sh, name) : -1;
  if (loc >= 0) grl_shader_set_value_float (sh, loc, a);
}

static void
set_2f (GrlShader *sh, const char *name, float a, float b)
{
  gint loc = sh ? grl_shader_get_location (sh, name) : -1;
  if (loc >= 0) grl_shader_set_value_vec2 (sh, loc, a, b);
}

static void
set_3f (GrlShader *sh, const char *name, float a, float b, float c)
{
  gint loc = sh ? grl_shader_get_location (sh, name) : -1;
  if (loc >= 0) grl_shader_set_value_vec3 (sh, loc, a, b, c);
}

static void
set_4f (GrlShader *sh, const char *name, float a, float b, float c, float d)
{
  gint loc = sh ? grl_shader_get_location (sh, name) : -1;
  if (loc >= 0) grl_shader_set_value_vec4 (sh, loc, a, b, c, d);
}

/* Everything about G that is not a texture.  On Emacs's thread, where the
 * shared raylib GL context is current; the values stay in the programs. */
static void
globe_uniforms (GnuseyeGlobe *g)
{
  /* The bundled clouds are a picture; radar and satellite cloud layers
   * are data.  Data wins. */
  gboolean weather = g->weather_alpha > 0.0f
    && cmacs_gnuseye_tex_id (g->map[CMACS_GNUSEYE_MAP_WEATHER]) != 0;

  set_3f (g->shader, "have",
          cmacs_gnuseye_tex_id (g->map[CMACS_GNUSEYE_MAP_NIGHT])
            ? s_look.city_lights : 0.0f,
          !weather && cmacs_gnuseye_tex_id (g->map[CMACS_GNUSEYE_MAP_CLOUDS])
            ? s_look.clouds : 0.0f,
          weather ? g->weather_alpha : 0.0f);
  set_3f (g->shader, "sunDir", s_sun_dir[0], s_sun_dir[1], s_sun_dir[2]);
  set_f (g->shader, "nightFloor", s_look.night_floor);
  set_f (g->shader, "atmos", s_look.atmosphere);
  if (g->flat)
    set_2f (g->shader, "flatSize", (float) (2.0 * M_PI * GNUSEYE_GLOBE_RADIUS),
            (float) (M_PI * GNUSEYE_GLOBE_RADIUS));

  set_3f (g->halo_shader, "sunDir", s_sun_dir[0], s_sun_dir[1], s_sun_dir[2]);
  set_2f (g->halo_shader, "size", (float) GNUSEYE_GLOBE_RADIUS, ATMOS_THICK);
  set_f (g->halo_shader, "atmos", s_look.atmosphere);

  if (g->sky_shader)
    {
      /* Rows of the J2000 equatorial -> galactic rotation. */
      static const double gal[3][3] = {
        { -0.0548755604, -0.8734370902, -0.4838350155 },
        {  0.4941094279, -0.4448296300,  0.7469822445 },
        { -0.8676661490, -0.1980763734,  0.4559837762 } };
      static const char *const name[3] = { "galX", "galY", "galZ" };
      double c = cos (s_gmst_deg * GNUSEYE_DEG2RAD);
      double s = sin (s_gmst_deg * GNUSEYE_DEG2RAD);
      int i;

      /* World -> Earth-fixed is (x, -z, y); Earth-fixed -> equatorial
       * turns by the sidereal angle about the pole. */
      for (i = 0; i < 3; i++)
        set_3f (g->sky_shader, name[i],
                (float) (gal[i][0] * c + gal[i][1] * s),
                (float) gal[i][2],
                (float) (gal[i][0] * s - gal[i][1] * c));
      /* Without a map raylib samples its own white texel. */
      set_f (g->sky_shader, "gain",
             cmacs_gnuseye_tex_id (g->map[CMACS_GNUSEYE_MAP_SKY])
               ? s_look.stars : 0.0f);
    }
}

/* A map of globe DATA got a new GL texture. */
static void
globe_map_changed (CmacsGnuseyeTex *t, gpointer data)
{
  static const int slot[CMACS_GNUSEYE_N_MAPS] =
    { MATERIAL_MAP_ALBEDO, MATERIAL_MAP_METALNESS, MATERIAL_MAP_NORMAL,
      MATERIAL_MAP_ROUGHNESS, MATERIAL_MAP_ALBEDO };
  GnuseyeGlobe *g = data;
  int i;

  for (i = 0; i < CMACS_GNUSEYE_N_MAPS; i++)
    if (g->map[i] == t)
      cmacs_gnuseye_tex_bind_map
        (t, i == CMACS_GNUSEYE_MAP_SKY ? g->sky_model : g->model, slot[i]);
  globe_uniforms (g);
  request_redraw (g->r);
}

/* MODEL draws with SHADER from now on; the shader must outlive it (raylib
 * copies the struct). */
static void
model_use_shader (GrlModel *model, GrlShader *shader)
{
  GrlMaterial *mat = grl_material_new_default ();

  if (shader)
    {
      Shader *sh = (Shader *) grl_shader_get_handle (shader);
      grl_material_set_shader (mat, shader);
      /* texture0..2 are raylib's own names; the fourth is ours. */
      if (sh && sh->locs)
        sh->locs[SHADER_LOC_MAP_ROUGHNESS] =
          grl_shader_get_location (shader, "texture3");
    }
  grl_model_set_material (model, 0, mat);
  /* grl_model_set_material copies the raw raylib struct WITHOUT taking a
   * reference, so the material has to live as long as the model. */
  g_object_set_data_full (G_OBJECT (model), "gnuseye-mat", mat,
                          g_object_unref);
}

static GrlModel *
sphere_model (double radius, int rings, int slices)
{
  GrlMesh *mesh = grl_mesh_new_sphere ((gfloat) radius, rings, slices);
  GrlModel *model;

  if (!mesh) return NULL;
  model = grl_model_new_from_mesh (mesh);
  g_object_unref (mesh);
  return model;
}

/* ── Procedural fallback texture ─────────────────────────────────────
 * An equirectangular ocean with a lat/lon graticule: a recognisable,
 * orientation-bearing globe while there is no map, or none yet. */
static void
upload_procedural_earth (CmacsGnuseyeTex *t)
{
  enum { W = 1024, H = 512 };
  guint8 *px = g_malloc ((gsize) W * H * 4);
  int x, y;

  for (y = 0; y < H; y++)
    {
      double lat = 90.0 - (y + 0.5) / H * 180.0;
      double k = cos (lat * GNUSEYE_DEG2RAD);   /* 1 equator .. 0 poles */
      double dlat = fabs (remainder (lat, 15.0));
      for (x = 0; x < W; x++)
        {
          guint8 *p = px + ((gsize) y * W + x) * 4;
          double lon = (x + 0.5) / W * 360.0 - 180.0;
          double dlon = fabs (remainder (lon, 15.0)) * k;
          double line = MAX (0.0, 1.0 - MIN (dlat, dlon) / 0.28);
          if (fabs (lat) > 82.0) line = 0.0;
          p[0] = (guint8) (13 + 16 * k + 22 * line);
          p[1] = (guint8) (30 + 44 * k + 30 * line);
          p[2] = (guint8) (62 + 52 * k + 34 * line);
          p[3] = 0;                     /* not water: no glint, no tint */
        }
    }
  cmacs_gnuseye_tex_upload_rgba (t, px, W, H);
  g_free (px);
}

/* ── Build / teardown ───────────────────────────────────────────────── */

/* Load PATH into map WHICH of G; NULL drops the map. */
static gboolean
globe_load_map (GnuseyeGlobe *g, CmacsGnuseyeMap which, const char *path)
{
  CmacsGnuseyeTexKind kind =
    which == CMACS_GNUSEYE_MAP_DAY ? CMACS_GNUSEYE_TEX_EARTH
    : which == CMACS_GNUSEYE_MAP_CLOUDS ? CMACS_GNUSEYE_TEX_GRAY
    : CMACS_GNUSEYE_TEX_COLOR;

  if ((int) which < 0 || which >= CMACS_GNUSEYE_N_MAPS
      || which == CMACS_GNUSEYE_MAP_WEATHER)
    return FALSE;
  if (!path)
    {
      CmacsGnuseyeTex *old = g->map[which];
      if (!cmacs_gnuseye_tex_path (old)) return TRUE;
      cmacs_gnuseye_tex_forget (old, g);
      g->map[which] = cmacs_gnuseye_tex_new ();
      cmacs_gnuseye_tex_set_changed (g->map[which], globe_map_changed, g);
      if (which == CMACS_GNUSEYE_MAP_DAY)
        upload_procedural_earth (g->map[which]);
      globe_map_changed (g->map[which], g);
      cmacs_gnuseye_tex_unref (old);
      return TRUE;
    }
  if (g_strcmp0 (path, cmacs_gnuseye_tex_path (g->map[which])) == 0)
    return TRUE;
  return cmacs_gnuseye_tex_load (g->map[which], path, s_look.max_texture,
                                 kind);
}

/* Build the background as either the textured Earth sphere or the flat
 * equirectangular map (vector geography drapes onto both via gxyz).  The
 * maps of a globe already there move over to the new one. */
static gboolean
build_globe (CmacsLibregnumRenderCtx *r, const char *base_texture_path,
             gboolean flat)
{
  GnuseyeGlobe *g, *old = globe_state (r);
  GrlModel *model = NULL, *halo = NULL;
  int i;

  if (!r) return FALSE;
  if (flat)
    {
      GrlMesh *mesh =
        grl_mesh_new_plane ((gfloat) (2.0 * M_PI * GNUSEYE_GLOBE_RADIUS),
                            (gfloat) (M_PI * GNUSEYE_GLOBE_RADIUS), 1, 1);
      if (!mesh) return FALSE;
      model = grl_model_new_from_mesh (mesh);
      g_object_unref (mesh);
    }
  else
    /* Fine enough that the limb is a curve at any zoom. */
    model = sphere_model (GNUSEYE_GLOBE_RADIUS, 96, 192);
  if (!model) return FALSE;

  g = g_new0 (GnuseyeGlobe, 1);
  g->r = r;
  g->model = model;
  g->flat = flat;
  g->shader = grl_shader_new_from_memory (s_vs, s_globe_fs, NULL);
  model_use_shader (model, g->shader);

  if (!flat)
    {
      g->sky_shader = grl_shader_new_from_memory (s_vs, s_sky_fs, NULL);
      g->sky_model = sphere_model (100.0, 24, 48);
      if (g->sky_model) model_use_shader (g->sky_model, g->sky_shader);
      g->halo_shader = grl_shader_new_from_memory (s_vs, s_halo_fs, NULL);
      halo = sphere_model (GNUSEYE_GLOBE_RADIUS * (1.0 + (double) ATMOS_THICK) * 1.01,
                           48, 96);
      if (halo) model_use_shader (halo, g->halo_shader);
    }

  for (i = 0; i < CMACS_GNUSEYE_N_MAPS; i++)
    {
      g->map[i] = (old && i != CMACS_GNUSEYE_MAP_WEATHER)
        ? cmacs_gnuseye_tex_ref (old->map[i]) : cmacs_gnuseye_tex_new ();
      cmacs_gnuseye_tex_set_changed (g->map[i], globe_map_changed, g);
    }
  g_object_set_data_full (G_OBJECT (model), "gnuseye-globe", g,
                          gnuseye_globe_free);

  if (!cmacs_gnuseye_tex_id (g->map[CMACS_GNUSEYE_MAP_DAY]))
    upload_procedural_earth (g->map[CMACS_GNUSEYE_MAP_DAY]);
  for (i = 0; i < CMACS_GNUSEYE_N_MAPS; i++)
    if (cmacs_gnuseye_tex_id (g->map[i]))
      globe_map_changed (g->map[i], g);
  globe_uniforms (g);

  /* The weather channels are qdata of the OLD background model and die
   * with the swap below.  The Elisp raster layers re-create theirs on the
   * next tick. */
  cmacs_libregnum_render_ctx_shell_set (r, "atmosphere", halo,
                                        0.0, 0.0, 0.0, TRUE, TRUE);
  cmacs_libregnum_render_ctx_set_sky_model (r, g->sky_model);
  cmacs_libregnum_render_ctx_set_background_model (r, model);
  cmacs_libregnum_render_ctx_set_background_spin (r, 0.0);
  /* The sphere occludes far-side labels/flags; the flat map does not. */
  cmacs_libregnum_render_ctx_set_occluder_radius (r,
    flat ? 0.0 : GNUSEYE_GLOBE_RADIUS);

  if (base_texture_path && *base_texture_path)
    globe_load_map (g, CMACS_GNUSEYE_MAP_DAY, base_texture_path);
  return TRUE;
}

gboolean
cmacs_gnuseye_build (CmacsLibregnumRenderCtx *r, const char *base_texture_path)
{
  return build_globe (r, base_texture_path, s_flat_mode);
}

/* The flat map from right above LAT/LON, HEIGHT up.  A slight lean keeps
 * the default +Y up well-defined and north (-Z) upward on the screen -- a
 * straight-down view would have a degenerate up vector. */
static void
flat_camera (CmacsLibregnumRenderCtx *r, double lat, double lon,
             double height, double fov)
{
  double x, y, z;

  gnuseye_latlon_to_flat (lat, lon, 0.0, &x, &y, &z);
  cmacs_libregnum_render_ctx_set_camera_state (r, x, height, z + height * 0.12,
                                               x, 0.0, z, fov);
}

gboolean
cmacs_gnuseye_set_projection (CmacsLibregnumRenderCtx *r, gboolean flat)
{
  if (!r) return FALSE;
  s_flat_mode = flat;
  if (!build_globe (r, NULL, flat)) return FALSE;
  /* Reposition the camera via set_camera_state (which the orbit controller
   * honours). */
  if (flat)
    flat_camera (r, 0.0, 0.0, 30.0, 45.0);
  else
    {
      double cx, cy, cz;
      gnuseye_latlon_to_xyz (10.0, 0.0, 0.0, &cx, &cy, &cz);
      double n = sqrt (cx*cx + cy*cy + cz*cz);
      double k = 13.0 / (n > 0 ? n : 1.0);
      cmacs_libregnum_render_ctx_set_camera_state (r, cx*k, cy*k, cz*k,
                                                   0.0, 0.0, 0.0, 55.0);
    }
  return TRUE;
}

gboolean
cmacs_gnuseye_flat_p (CmacsLibregnumRenderCtx *r)
{
  (void) r;
  return s_flat_mode;
}

/* Public projection wrapper for the lisp.h side (e.g. add-label). */
void
cmacs_gnuseye_project (double lat, double lon, double alt,
                       double *x, double *y, double *z)
{
  gxyz (lat, lon, alt, x, y, z);
}

gboolean
cmacs_gnuseye_built_p (CmacsLibregnumRenderCtx *r)
{
  return r && cmacs_libregnum_render_ctx_get_background_model (r) != NULL;
}

gboolean
cmacs_gnuseye_globe_set_map (CmacsLibregnumRenderCtx *r,
                             CmacsGnuseyeMap which, const char *path)
{
  GnuseyeGlobe *g = globe_state (r);

  if (which == CMACS_GNUSEYE_MAP_RING)
    {
      g_free (s_ring_path);
      s_ring_path = g_strdup (path);
      return TRUE;
    }
  return g && globe_load_map (g, which, path);
}

const char *
cmacs_gnuseye_globe_get_map (CmacsLibregnumRenderCtx *r,
                             CmacsGnuseyeMap which)
{
  GnuseyeGlobe *g = globe_state (r);

  if (which == CMACS_GNUSEYE_MAP_RING) return s_ring_path;
  if (!g || (int) which < 0 || which >= CMACS_GNUSEYE_N_MAPS) return NULL;
  return cmacs_gnuseye_tex_path (g->map[which]);
}

void
cmacs_gnuseye_get_appearance (CmacsGnuseyeAppearance *out)
{
  *out = s_look;
}

void
cmacs_gnuseye_set_appearance (CmacsLibregnumRenderCtx *r,
                              const CmacsGnuseyeAppearance *look)
{
  GnuseyeGlobe *g = globe_state (r);

  s_look = *look;
  if (g) globe_uniforms (g);
}

void
cmacs_gnuseye_globe_set_weather (CmacsLibregnumRenderCtx *r,
                                 CmacsGnuseyeTex *t, float alpha)
{
  GnuseyeGlobe *g = globe_state (r);

  if (!g) return;
  g->weather_alpha = t ? alpha : 0.0f;
  if (t && g->map[CMACS_GNUSEYE_MAP_WEATHER] != t)
    {
      CmacsGnuseyeTex *old = g->map[CMACS_GNUSEYE_MAP_WEATHER];
      g->map[CMACS_GNUSEYE_MAP_WEATHER] = cmacs_gnuseye_tex_ref (t);
      cmacs_gnuseye_tex_forget (old, g);
      cmacs_gnuseye_tex_unref (old);
      cmacs_gnuseye_tex_set_changed (t, globe_map_changed, g);
      cmacs_gnuseye_tex_bind_map (t, g->model, MATERIAL_MAP_ROUGHNESS);
    }
  globe_uniforms (g);
}

void
cmacs_gnuseye_globe_set_spin (CmacsLibregnumRenderCtx *r, double deg)
{
  GnuseyeGlobe *g = globe_state (r);
  if (g) g->spin = deg;
  cmacs_libregnum_render_ctx_set_background_spin (r, deg);
}

double
cmacs_gnuseye_globe_get_spin (CmacsLibregnumRenderCtx *r)
{
  GnuseyeGlobe *g = globe_state (r);
  return g ? g->spin : 0.0;
}

/* ── Day/night terminator (dynamic sun direction) ───────────────────── */

void
cmacs_gnuseye_set_sun_direction (CmacsLibregnumRenderCtx *r,
                                 double x, double y, double z)
{
  GnuseyeGlobe *g = globe_state (r);

  s_sun_dir[0] = (float) x; s_sun_dir[1] = (float) y;
  s_sun_dir[2] = (float) z;
  if (g) globe_uniforms (g);
}

void
cmacs_gnuseye_sun_position (double out[3])
{
  int i;
  for (i = 0; i < 3; i++) out[i] = (double) (s_sun_dir[i] * SUN_DISTANCE);
}

void
cmacs_gnuseye_set_sun_time (CmacsLibregnumRenderCtx *r, double unix_s)
{
  double x, y, z;
  gnuseye_sun_unit (unix_s, &x, &y, &z);
  /* Greenwich sidereal time, low precision. */
  s_gmst_deg = fmod (280.46061837
                     + 360.98564736629 * (unix_s / 86400.0 - 10957.5), 360.0);
  cmacs_gnuseye_set_sun_direction (r, x, y, z);
}

/* ── Screen → globe ray pick ─────────────────────────────────────────── */

gboolean
cmacs_gnuseye_screen_to_globe (CmacsLibregnumRenderCtx *r,
                               double vx, double vy, int vw, int vh,
                               double *out_lat, double *out_lon)
{
  if (!r || vw <= 0 || vh <= 0 || !out_lat || !out_lon) return FALSE;

  double px, py, pz, tx, ty, tz, fov;
  cmacs_libregnum_render_ctx_get_camera_state (r, &px, &py, &pz,
                                               &tx, &ty, &tz, &fov);
  /* Camera basis: forward, right = forward x worldUp, up = right x forward. */
  double fx = tx - px, fy = ty - py, fz = tz - pz;
  double fn = sqrt (fx*fx + fy*fy + fz*fz);
  if (fn < 1e-9) return FALSE;
  fx /= fn; fy /= fn; fz /= fn;
  double ux = 0.0, uy = 1.0, uz = 0.0;       /* world up */
  double rx = fy*uz - fz*uy, ry = fz*ux - fx*uz, rz = fx*uy - fy*ux;
  double rn = sqrt (rx*rx + ry*ry + rz*rz);
  if (rn < 1e-6)                              /* looking along the pole */
    { ux = 0.0; uy = 0.0; uz = 1.0;
      rx = fy*uz - fz*uy; ry = fz*ux - fx*uz; rz = fx*uy - fy*ux;
      rn = sqrt (rx*rx + ry*ry + rz*rz); }
  rx /= rn; ry /= rn; rz /= rn;
  double tuxx = ry*fz - rz*fy, tuyy = rz*fx - rx*fz, tuzz = rx*fy - ry*fx;

  /* Pixel → camera-space ray direction (perspective). */
  double aspect = (double) vw / (double) vh;
  double th = tan (fov * 0.5 * GNUSEYE_DEG2RAD);
  double ndx = (2.0 * vx / vw - 1.0) * th * aspect;
  double ndy = (1.0 - 2.0 * vy / vh) * th;
  double dx = fx + ndx*rx + ndy*tuxx;
  double dy = fy + ndx*ry + ndy*tuyy;
  double dz = fz + ndx*rz + ndy*tuzz;
  double dn = sqrt (dx*dx + dy*dy + dz*dz);
  if (dn < 1e-9) return FALSE;
  dx /= dn; dy /= dn; dz /= dn;

  if (s_flat_mode)
    {
      double t, alt;
      if (dy > -1e-9 || py <= 0.0) return FALSE;    /* looking up */
      t = -py / dy;
      gnuseye_flat_to_latlon (px + t*dx, 0.0, pz + t*dz,
                              out_lat, out_lon, &alt);
      return fabs (*out_lat) <= 90.0 && fabs (*out_lon) <= 180.0;
    }

  /* Ray (origin = camera, dir D) ∩ sphere (centre origin, radius R). */
  double rad = GNUSEYE_GLOBE_RADIUS;
  double b = px*dx + py*dy + pz*dz;
  double c = px*px + py*py + pz*pz - rad*rad;
  double disc = b*b - c;
  if (disc < 0.0) return FALSE;              /* misses the globe */
  double sq = sqrt (disc);
  double t = -b - sq;
  if (t < 0.0) t = -b + sq;
  if (t < 0.0) return FALSE;
  double hx = px + t*dx, hy = py + t*dy, hz = pz + t*dz, alt;
  gnuseye_xyz_to_latlon (hx, hy, hz, out_lat, out_lon, &alt);
  return TRUE;
}

/* ── Markers: oriented 3D icons ─────────────────────────────────────── */

static void
v_norm (double v[3])
{
  double n = sqrt (v[0]*v[0] + v[1]*v[1] + v[2]*v[2]);
  if (n > 1e-12) { v[0]/=n; v[1]/=n; v[2]/=n; }
}

static void
v_cross (const double a[3], const double b[3], double o[3])
{
  o[0] = a[1]*b[2] - a[2]*b[1];
  o[1] = a[2]*b[0] - a[0]*b[2];
  o[2] = a[0]*b[1] - a[1]*b[0];
}

/* Euler angles (radians) for the rotation whose columns are (right, up,
 * fwd), matching the Rx*Ry*Rz order LrgShape3D applies at draw time.  The
 * icon is authored in a local frame x=right, y=up, z=forward(travel). */
static void
frame_euler (const double up[3], const double fwd[3], const double right[3],
             float *rx, float *ry, float *rz)
{
  double fx = fwd[0];
  if (fx > 1.0) fx = 1.0; else if (fx < -1.0) fx = -1.0;
  *ry = (float) asin (fx);
  double cb = cos (*ry);
  if (fabs (cb) > 1e-4)
    {
      *rx = (float) atan2 (-fwd[1], fwd[2]);
      *rz = (float) atan2 (-up[0], right[0]);
    }
  else
    {
      *rx = (float) atan2 (right[1], up[1]);
      *rz = 0.0f;
    }
}

/* A solid box of dims (w,h,d) along the local (right,up,fwd) axes, centred
 * at world P + lx*right + ly*up + lz*fwd, oriented by (rx,ry,rz). */
static void
add_box (CmacsLibregnumRenderCtx *r, const double P[3],
         const double R[3], const double U[3], const double F[3],
         float rx, float ry, float rz,
         double lx, double ly, double lz, double w, double h, double d,
         guint8 cr, guint8 cg, guint8 cb, guint8 ca)
{
  double wx = P[0] + lx*R[0] + ly*U[0] + lz*F[0];
  double wy = P[1] + lx*R[1] + ly*U[1] + lz*F[1];
  double wz = P[2] + lx*R[2] + ly*U[2] + lz*F[2];
  LrgCube3D *c = lrg_cube3d_new_at ((gfloat) wx, (gfloat) wy, (gfloat) wz,
                                    (gfloat) w, (gfloat) h, (gfloat) d);
  lrg_shape3d_set_rotation_xyz (LRG_SHAPE3D (c), rx, ry, rz);
  g_autoptr (GrlColor) col = grl_color_new (cr, cg, cb, ca);
  lrg_shape_set_color (LRG_SHAPE (c), col);
  cmacs_libregnum_render_ctx_add_drawable (r, c);
}

static void
add_sphere (CmacsLibregnumRenderCtx *r, const double P[3], double radius,
            guint8 cr, guint8 cg, guint8 cb, guint8 ca)
{
  LrgSphere3D *s = lrg_sphere3d_new_at ((gfloat) P[0], (gfloat) P[1],
                                        (gfloat) P[2], (gfloat) radius);
  g_autoptr (GrlColor) col = grl_color_new (cr, cg, cb, ca);
  lrg_shape_set_color (LRG_SHAPE (s), col);
  cmacs_libregnum_render_ctx_add_drawable (r, s);
}

/* Vertical altitude exaggeration so markers separate visibly from the
 * surface (10 km of real aircraft altitude is sub-pixel otherwise).  The
 * detail view still reports the true altitude. */
static double
kind_alt_exag (int kind)
{
  switch (kind)
    {
    case CMACS_GNUSEYE_MARKER_AIRCRAFT:  return 45.0;
    case CMACS_GNUSEYE_MARKER_SATELLITE: return 1.0;
    case CMACS_GNUSEYE_MARKER_LAUNCH:    return 4.0;
    /* Default 1.0 (honour :alt verbatim) so celestial bodies -- the Moon,
     * planets, probes on their compressed shells -- lift off the surface.
     * Surface feeds pass alt 0, so they are unaffected. */
    default:                             return 1.0;
    }
}

void
cmacs_gnuseye_clear_markers (CmacsLibregnumRenderCtx *r)
{
  /* The persistent globe is the background model, not a drawable, so a
   * full drawable clear wipes only the per-tick markers/arcs.  Also drop
   * the per-tick polygon fills (alert zones), which are rebuilt with the
   * markers; the persistent (choropleth/aurora) fills survive. */
  if (r)
    {
      cmacs_libregnum_render_ctx_clear_drawables (r);
      cmacs_libregnum_render_ctx_clear_polygon_models (r);
    }
}

int
cmacs_gnuseye_add_marker (CmacsLibregnumRenderCtx *r, int kind,
                          double lat, double lon, double alt_m, double heading,
                          double scale, unsigned int rgba,
                          const char *id, const char *label, int label_mode)
{
  if (!r) return -1;

  guint8 cr = (rgba >> 24) & 0xff, cg = (rgba >> 16) & 0xff;
  guint8 cb = (rgba >> 8) & 0xff,  ca = rgba & 0xff;
  if (ca == 0) ca = 255;
  double s = 0.11 * (scale > 0 ? scale : 1.0);   /* icon base size */

  /* Local tangent frame: up = surface normal, fwd = travel direction.  On the
   * flat map the frame is constant: up = +Y (out of the plane), east = +X,
   * north = -Z. */
  double up[3], east[3], north[3], fwd[3], right[3];
  if (s_flat_mode)
    {
      up[0]=0; up[1]=1; up[2]=0;  east[0]=1; east[1]=0; east[2]=0;
      north[0]=0; north[1]=0; north[2]=-1;
    }
  else
    gnuseye_enu_basis (lat, lon, up, east, north);
  if (heading >= 0.0)
    {
      double h = heading * GNUSEYE_DEG2RAD, ch = cos (h), sh = sin (h);
      fwd[0] = ch*north[0] + sh*east[0];
      fwd[1] = ch*north[1] + sh*east[1];
      fwd[2] = ch*north[2] + sh*east[2];
    }
  else { fwd[0]=north[0]; fwd[1]=north[1]; fwd[2]=north[2]; }
  v_norm (fwd);
  v_cross (up, fwd, right); v_norm (right);
  float rx, ry, rz;
  frame_euler (up, fwd, right, &rx, &ry, &rz);

  /* Elevated position P (render altitude) and surface point P0. */
  double render_alt = alt_m * kind_alt_exag (kind);
  double P[3], P0[3];
  gxyz (lat, lon, render_alt, &P[0], &P[1], &P[2]);
  gxyz (lat, lon, 0.0, &P0[0], &P0[1], &P0[2]);
  /* Sit surface icons just above the skin to avoid z-fighting. */
  if (render_alt <= 0.0)
    { P[0]+=up[0]*s*0.5; P[1]+=up[1]*s*0.5; P[2]+=up[2]*s*0.5; }

  switch (kind)
    {
    case CMACS_GNUSEYE_MARKER_AIRCRAFT:
      /* tapered nose + fuselage + swept wings + 2 engines + tailplane +
       * fin (nose at +fwd). */
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0,0.62*s,  0.12*s,0.12*s,0.40*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0,0,       0.20*s,0.20*s,1.10*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0,-0.04*s, 1.62*s,0.05*s,0.36*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, -0.52*s,-0.09*s,0.02*s, 0.13*s,0.13*s,0.34*s, 70,70,80,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz,  0.52*s,-0.09*s,0.02*s, 0.13*s,0.13*s,0.34*s, 70,70,80,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0,-0.58*s, 0.66*s,0.05*s,0.22*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0.17*s,-0.58*s,0.05*s,0.34*s,0.24*s, cr,cg,cb,ca);
      break;
    case CMACS_GNUSEYE_MARKER_SHIP:
      /* tapered bow + hull + white superstructure + funnel (bow at +fwd). */
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0.02*s,0.72*s, 0.22*s,0.17*s,0.32*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0,0,        0.40*s,0.20*s,1.30*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0.20*s,-0.15*s,0.28*s,0.22*s,0.45*s, 235,235,245,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0.40*s,-0.30*s,0.10*s,0.20*s,0.12*s, 60,60,70,ca);
      break;
    case CMACS_GNUSEYE_MARKER_SATELLITE:
      /* body + two solar panels along the right axis. */
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0,0,        0.32*s,0.30*s,0.42*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, -0.78*s,0,0,  0.75*s,0.04*s,0.55*s, 40,90,160,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz,  0.78*s,0,0,  0.75*s,0.04*s,0.55*s, 40,90,160,ca);
      break;
    case CMACS_GNUSEYE_MARKER_LAUNCH:
      /* upright rocket: body + nose. */
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0.45*s,0,   0.18*s,0.95*s,0.18*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,1.02*s,0,   0.13*s,0.22*s,0.13*s, 255,255,255,ca);
      break;
    case CMACS_GNUSEYE_MARKER_QUAKE:
      /* magnitude-sized glowing sphere. */
      add_sphere (r, P, 0.9*s, cr,cg,cb,ca);
      break;
    case CMACS_GNUSEYE_MARKER_FIRE:
      /* small flame: tapered stack of boxes. */
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0.18*s,0,   0.35*s,0.36*s,0.35*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0.45*s,0,   0.18*s,0.30*s,0.18*s, 255,230,120,ca);
      break;
    case CMACS_GNUSEYE_MARKER_CAMERA:
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0,0,        0.4*s,0.3*s,0.5*s, cr,cg,cb,ca);
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0,0.35*s,   0.18*s,0.18*s,0.2*s, 30,30,40,ca);
      break;
    case CMACS_GNUSEYE_MARKER_STORM:
      /* Tropical cyclone: white eye + translucent flattened disc + three
       * tapered spiral arms of box segments.  Spiral chirality follows the
       * hemisphere (counterclockwise seen from above in the north,
       * clockwise in the south -- real cyclonic rotation). */
      {
        double hemi = (lat >= 0.0) ? 1.0 : -1.0;
        add_sphere (r, P, 0.20*s, 255, 255, 255, ca);
        add_box (r, P, right, up, fwd, rx, ry, rz,
                 0, 0.02*s, 0, 1.55*s, 0.045*s, 1.55*s,
                 cr, cg, cb, (guint8) (ca * 0.35));
        for (int arm = 0; arm < 3; arm++)
          for (int seg = 0; seg < 4; seg++)
            {
              double t = seg / 3.0;
              double psi = hemi * (0.55 + 2.05 * t)
                           + arm * (2.0 * M_PI / 3.0);
              double rad = s * (0.32 + 0.60 * t);
              double cpsi = cos (psi), spsi = sin (psi);
              /* Rotate the tangent basis about `up' so the segment lies
               * along the local spiral tangent. */
              double a = psi + hemi * 1.05;
              double casn = cos (a), sasn = sin (a);
              double right2[3], fwd2[3];
              for (int i = 0; i < 3; i++)
                {
                  right2[i] = casn * right[i] + sasn * fwd[i];
                  fwd2[i]   = -sasn * right[i] + casn * fwd[i];
                }
              float rx2, ry2, rz2;
              frame_euler (up, fwd2, right2, &rx2, &ry2, &rz2);
              double off[3];
              for (int i = 0; i < 3; i++)
                off[i] = P[i] + rad * (cpsi * right[i] + spsi * fwd[i])
                         + 0.05*s * up[i];
              double len = s * (0.34 - 0.06 * seg);
              double wid = s * (0.13 - 0.015 * seg);
              add_box (r, off, right2, up, fwd2, rx2, ry2, rz2,
                       0, 0, 0, wid, 0.05*s, len, cr, cg, cb, ca);
            }
      }
      break;
    case CMACS_GNUSEYE_MARKER_CITY:
    default:
      /* pin: stalk + bead. */
      add_box (r, P, right, up, fwd, rx,ry,rz, 0,0.18*s,0,   0.05*s,0.36*s,0.05*s, cr,cg,cb,ca);
      { double bead[3] = { P[0]+up[0]*0.42*s, P[1]+up[1]*0.42*s,
                           P[2]+up[2]*0.42*s };
        add_sphere (r, bead, 0.12*s, cr,cg,cb,ca); }
      break;
    }

  /* Drop-line from an elevated marker to its ground point: reads altitude
   * and pins the marker to a lat/lon, like a flight tracker.  Capped so
   * near-Earth traffic (aircraft ~4.5e5 m exaggerated, LEO satellites
   * ~4e5 m) keeps its line, but celestial bodies on their shells do not
   * drag a giant line to their subpoint. */
  if (render_alt > 0.0 && render_alt <= 2.0e6)
    {
      cmacs_gnuseye_line (r, FALSE, P[0], P[1], P[2], P0[0], P0[1], P0[2],
                          ((guint32) cr << 24) | ((guint32) cg << 16)
                          | ((guint32) cb << 8) | 80u, 1.0f, 0.0f,
                          CMACS_GNUSEYE_LINE_PLAIN);
    }

  /* Pickable node at the icon centre, AABB sized to the icon. */
  float hw = (gfloat) (s * 1.1);
  guint nid = cmacs_libregnum_render_ctx_add_node (r, id, label, FALSE, 0, -1,
                                                   (gfloat) P[0], (gfloat) P[1],
                                                   (gfloat) P[2], hw, hw, hw);
  cmacs_libregnum_render_ctx_set_node_label_mode (r, (gint) nid, label_mode);
  return (int) nid;
}

void
cmacs_gnuseye_add_arc (CmacsLibregnumRenderCtx *r,
                       const double *lats, const double *lons,
                       const double *alts, int n, unsigned int rgba)
{
  if (!r || !lats || !lons || n < 2) return;
  if ((rgba & 0xff) == 0) rgba |= 160;
  for (int i = 0; i + 1 < n; i++)
    {
      double x0, y0, z0, x1, y1, z1;
      double a0 = alts ? alts[i] : 0.0, a1 = alts ? alts[i+1] : 0.0;
      gxyz (lats[i], lons[i], a0, &x0, &y0, &z0);
      gxyz (lats[i+1], lons[i+1], a1, &x1, &y1, &z1);
      /* A long way round the flat map's edge is not a line across it. */
      if (s_flat_mode && fabs (lons[i+1] - lons[i]) > 180.0) continue;
      cmacs_gnuseye_line (r, FALSE, x0, y0, z0, x1, y1, z1, rgba,
                          1.8f, 0.0f, s_flat_mode ? CMACS_GNUSEYE_LINE_PLAIN
                                                  : CMACS_GNUSEYE_LINE_TRAIL);
    }
}

/* ── Coastline overlay (vector geography, our convention) ───────────── */

#define COAST_LIFT_M 9000.0   /* lift the lines just above the skin */

void
cmacs_gnuseye_add_coastline (CmacsLibregnumRenderCtx *r,
                             const double *lats, const double *lons,
                             int n, unsigned int rgba, double width,
                             double fade)
{
  if (!r || !lats || !lons || n < 2) return;
  if ((rgba & 0xff) == 0) rgba |= 255;
  for (int i = 0; i + 1 < n; i++)
    {
      double x0, y0, z0, x1, y1, z1;
      if (s_flat_mode && fabs (lons[i+1] - lons[i]) > 180.0) continue;
      gxyz (lats[i], lons[i], COAST_LIFT_M, &x0, &y0, &z0);
      gxyz (lats[i+1], lons[i+1], COAST_LIFT_M, &x1, &y1, &z1);
      cmacs_gnuseye_line (r, TRUE, x0, y0, z0, x1, y1, z1, rgba,
                          (float) (width > 0.0 ? width : 1.2),
                          (float) fade,
                          s_flat_mode ? CMACS_GNUSEYE_LINE_PLAIN
                                      : CMACS_GNUSEYE_LINE_SURFACE);
    }
}

void
cmacs_gnuseye_clear_coastlines (CmacsLibregnumRenderCtx *r)
{
  if (r) cmacs_libregnum_render_ctx_clear_static_drawables (r);
}

/* ── Filled polygons (translucent draped regions) ───────────────────── */

#define POLY_LIFT_M     5000.0    /* drape fills above the skin, below coasts */
#define POLY_EDGE_STEP_M 150000.0 /* great-circle densify: ~one sample/150 km */
#define POLY_MAX_VERTS  65000     /* guint16 index ceiling (leave headroom) */

/* Build a translucent draped polygon model from a lat/lon ring.  The ring is
 * densified along great circles, then triangulated as a POLAR GRID: concentric
 * rings interpolated from the centroid out to the perimeter, so every triangle
 * is small and hugs the sphere (a plain centroid fan chords below the surface
 * for large spans and gets occluded by the globe).  Robust for the convex /
 * star-shaped regions we draw (alert zones, aurora bands, countries); strongly
 * concave rings may show minor artifacts (ear-clip is the future refinement).
 * Returns a GrlModel* (transfer full) or NULL. */
static GrlModel *
build_polygon_model (const double *lats, const double *lons, int n,
                     guint8 cr, guint8 cg, guint8 cb, guint8 ca)
{
  if (!lats || !lons || n < 3) return NULL;

  /* Drop an explicit closing vertex if the ring repeats its first point. */
  int m = n;
  if (m >= 4 && fabs (lats[0] - lats[m-1]) < 1e-9
      && fabs (lons[0] - lons[m-1]) < 1e-9)
    m--;
  if (m < 3) return NULL;

  /* Centroid (mean of surface vectors -> back to lat/lon). */
  double cx = 0, cy = 0, cz = 0;
  for (int i = 0; i < m; i++)
    {
      double x, y, z;
      gxyz (lats[i], lons[i], 0.0, &x, &y, &z);
      cx += x; cy += y; cz += z;
    }
  double clat, clon, cdummy;
  if (s_flat_mode)
    gnuseye_flat_to_latlon (cx / m, 0.0, cz / m, &clat, &clon, &cdummy);
  else
    gnuseye_xyz_to_latlon (cx, cy, cz, &clat, &clon, &cdummy);

  /* Densified perimeter as lat/lon (great-circle samples along each edge). */
  GArray *plat = g_array_new (FALSE, FALSE, sizeof (double));
  GArray *plon = g_array_new (FALSE, FALSE, sizeof (double));
  double maxd = 0.0;
  for (int i = 0; i < m; i++)
    {
      double la0 = lats[i], lo0 = lons[i];
      double la1 = lats[(i + 1) % m], lo1 = lons[(i + 1) % m];
      double dseg = gnuseye_haversine_m (la0, lo0, la1, lo1);
      int steps = (int) (dseg / POLY_EDGE_STEP_M);
      if (steps < 1) steps = 1;
      if (steps > 128) steps = 128;
      for (int s = 0; s < steps; s++)
        {
          double t = (double) s / steps, la, lo;
          gnuseye_great_circle_point (la0, lo0, la1, lo1, t, &la, &lo);
          g_array_append_val (plat, la);
          g_array_append_val (plon, lo);
          double d = gnuseye_haversine_m (clat, clon, la, lo);
          if (d > maxd) maxd = d;
        }
    }
  guint perim = plat->len;
  if (perim < 3)
    { g_array_free (plat, TRUE); g_array_free (plon, TRUE); return NULL; }

  /* Radial ring count: one ring per ~200 km of the largest radius keeps the
   * fill draped without exploding the vertex count. */
  int rings = (int) (maxd / 200000.0);
  if (rings < 1) rings = 1;
  if (rings > 24) rings = 24;
  /* Keep within the guint16 index ceiling. */
  while ((guint) (rings + 1) * perim > POLY_MAX_VERTS && rings > 1)
    rings--;

  GArray *verts = g_array_new (FALSE, FALSE, sizeof (gfloat)); /* xyz triples */
  GArray *idx   = g_array_new (FALSE, FALSE, sizeof (guint16));

  /* Vertex grid: ring r in 0..rings, perimeter index i in 0..perim-1.
   * Ring 0 collapses onto the centroid; ring `rings' is the perimeter. */
  for (int r = 0; r <= rings; r++)
    {
      double frac = (double) r / rings;
      for (guint i = 0; i < perim; i++)
        {
          double la, lo;
          gnuseye_great_circle_point (clat, clon,
                                      g_array_index (plat, double, i),
                                      g_array_index (plon, double, i),
                                      frac, &la, &lo);
          double x, y, z;
          gxyz (la, lo, POLY_LIFT_M, &x, &y, &z);
          gfloat v[3] = { (gfloat) x, (gfloat) y, (gfloat) z };
          g_array_append_vals (verts, v, 3);
        }
    }
  g_array_free (plat, TRUE);
  g_array_free (plon, TRUE);

  for (int r = 0; r < rings; r++)
    for (guint i = 0; i < perim; i++)
      {
        guint inext = (i + 1) % perim;
        guint16 v00 = (guint16) (r * perim + i);
        guint16 v01 = (guint16) (r * perim + inext);
        guint16 v10 = (guint16) ((r + 1) * perim + i);
        guint16 v11 = (guint16) ((r + 1) * perim + inext);
        guint16 t1[3] = { v00, v10, v11 };
        guint16 t2[3] = { v00, v11, v01 };
        g_array_append_vals (idx, t1, 3);
        g_array_append_vals (idx, t2, 3);
      }

  GrlMesh *mesh = grl_mesh_new_custom ((const gfloat *) verts->data,
                                       verts->len / 3, NULL,
                                       (const guint16 *) idx->data, idx->len);
  g_array_free (verts, TRUE);
  g_array_free (idx, TRUE);
  if (!mesh) return NULL;

  GrlModel *model = grl_model_new_from_mesh (mesh);
  g_object_unref (mesh);
  if (!model) return NULL;

  GrlMaterial *mat = grl_material_new_default ();
  g_autoptr (GrlColor) col = grl_color_new (cr, cg, cb, ca);
  grl_material_set_map_color (mat, GRL_MATERIAL_MAP_ALBEDO, col);
  grl_model_set_material (model, 0, mat);
  return model;
}

void
cmacs_gnuseye_add_polygon (CmacsLibregnumRenderCtx *r,
                           const double *lats, const double *lons,
                           int n, unsigned int rgba, gboolean persistent)
{
  if (!r || !lats || !lons || n < 3) return;
  guint8 cr = (rgba >> 24) & 0xff, cg = (rgba >> 16) & 0xff;
  guint8 cb = (rgba >> 8) & 0xff,  ca = rgba & 0xff;
  if (ca == 0) ca = 110;                       /* default see-through wash */
  GrlModel *model = build_polygon_model (lats, lons, n, cr, cg, cb, ca);
  if (!model) return;
  if (persistent)
    cmacs_libregnum_render_ctx_add_static_polygon_model (r, model);
  else
    cmacs_libregnum_render_ctx_add_polygon_model (r, model);
}

void
cmacs_gnuseye_clear_polygons (CmacsLibregnumRenderCtx *r, gboolean persistent)
{
  if (!r) return;
  if (persistent)
    cmacs_libregnum_render_ctx_clear_static_polygon_models (r);
  else
    cmacs_libregnum_render_ctx_clear_polygon_models (r);
}

/* ── Country flags (camera-facing billboards) ───────────────────────── */

#define FLAG_LIFT_M 25000.0

int
cmacs_gnuseye_add_flag (CmacsLibregnumRenderCtx *r, double lat, double lon,
                        const char *flag_path, double size)
{
  if (!r || !flag_path) return -1;
  GrlTexture *tex = grl_texture_new_from_file (flag_path);
  if (!tex) return -1;
  /* 80 pixels wide and drawn at about twenty. */
  grl_texture_gen_mipmaps (tex);
  grl_texture_set_filter (tex, GRL_TEXTURE_FILTER_TRILINEAR);
  double x, y, z;
  gxyz (lat, lon, FLAG_LIFT_M, &x, &y, &z);
  cmacs_libregnum_render_ctx_add_billboard (r, (float) x, (float) y, (float) z,
                                            tex, (float) (size > 0 ? size
                                                                   : 0.25));
  return 0;
}

void
cmacs_gnuseye_clear_flags (CmacsLibregnumRenderCtx *r)
{
  if (r) cmacs_libregnum_render_ctx_clear_billboards (r);
}

/* ── Camera ─────────────────────────────────────────────────────────── */

void
cmacs_gnuseye_camera_goto (CmacsLibregnumRenderCtx *r,
                           double lat, double lon, double range)
{
  if (!r) return;
  /* Re-aiming at the globe ends any off-origin body orbit (zoom returns to
   * globe-relative); home / deselect / every fly-to route through here. */
  cmacs_libregnum_render_ctx_set_focus_min (r, 0.0);
  if (s_flat_mode)
    {
      double q, fv;
      cmacs_libregnum_render_ctx_get_camera_state (r, &q, &q, &q, &q, &q, &q,
                                                   &fv);
      flat_camera (r, lat, lon, 1.6 * (range > 0 ? range : 12.0),
                   fv > 0 ? fv : 45.0);
      return;
    }
  double dx, dy, dz;
  gxyz (lat, lon, 0.0, &dx, &dy, &dz);
  double len = sqrt (dx*dx + dy*dy + dz*dz);
  if (len <= 0) return;
  dx /= len; dy /= len; dz /= len;
  double dist = GNUSEYE_GLOBE_RADIUS + (range > 0 ? range : 12.0);

  double px, py, pz, tx, ty, tz, fov;
  cmacs_libregnum_render_ctx_get_camera_state (r, &px, &py, &pz,
                                               &tx, &ty, &tz, &fov);
  cmacs_libregnum_render_ctx_set_camera_state (r,
                                               dx * dist, dy * dist, dz * dist,
                                               0.0, 0.0, 0.0,
                                               fov > 0 ? fov : 45.0);
}

/* ── Textured celestial bodies ─────────────────────────────────────────────
 * Each body is a textured sphere, mapped like the Earth, in the render
 * ctx's persistent body-model list and positioned per tick.  The flat
 * marker sphere stays underneath (slightly smaller) as the pick target and
 * keyless fallback. */

/* What haze shows at a body's edge: r, g, b, strength. */
static const struct { const char *name; float rim[4]; } s_body_rim[] = {
  { "venus",   { 1.00f, 0.92f, 0.72f, 0.80f } },
  { "mars",    { 0.95f, 0.66f, 0.50f, 0.45f } },
  { "jupiter", { 0.86f, 0.80f, 0.74f, 0.35f } },
  { "saturn",  { 0.95f, 0.88f, 0.68f, 0.40f } },
  { "uranus",  { 0.66f, 0.95f, 1.00f, 0.75f } },
  { "neptune", { 0.42f, 0.62f, 1.00f, 0.75f } } };

/* Saturn's rings in planet radii: the C ring's inner edge to just past the
 * F ring, which is what the ring map covers. */
#define RING_INNER 1.236f
#define RING_OUTER 2.327f

static void
gnuseye_body_free (gpointer p)
{
  GnuseyeBody *b = p;

  cmacs_gnuseye_tex_forget (b->tex, b);
  cmacs_gnuseye_tex_unref (b->tex);
  g_clear_object (&b->shader);
  g_free (b);
}

static void
body_map_changed (CmacsGnuseyeTex *t, gpointer data)
{
  GnuseyeBody *b = data;

  cmacs_gnuseye_tex_bind_map (t, b->model, MATERIAL_MAP_ALBEDO);
  if (cmacs_gnuseye_tex_id (t))
    set_4f (b->shader, "plain", 0.0f, 0.0f, 0.0f, 0.0f);
  request_redraw (b->r);
}

static void
body_sun (GrlShader *sh)
{
  /* Data has to be readable on a planet's night side as well. */
  set_f (sh, "nightFloor", s_look.night_floor);
  set_3f (sh, "sunPos", s_sun_dir[0] * SUN_DISTANCE,
          s_sun_dir[1] * SUN_DISTANCE, s_sun_dir[2] * SUN_DISTANCE);
}

/* The rings round a Saturn of RADIUS at X,Y,Z.  Kept as a shell: seen from
 * both sides, blended, hidden by the planet where it is in front. */
static void
build_ring (CmacsLibregnumRenderCtx *r, double radius,
            double x, double y, double z)
{
  enum { SEG = 128 };
  gfloat verts[(SEG + 1) * 2 * 3];
  guint16 idx[SEG * 6];
  double pole[3], u[3], v[3], ra, dec;
  GnuseyeBody *b;
  GrlMesh *mesh;
  GrlModel *model;
  int i, k;

  if (!s_ring_path) return;
  /* Saturn's pole, RA 40.6 Dec 83.5, turned with the Earth.  It is close
   * enough to ours that the turning does not show afterwards. */
  ra = (40.59 - s_gmst_deg) * GNUSEYE_DEG2RAD;
  dec = 83.54 * GNUSEYE_DEG2RAD;
  pole[0] = cos (dec) * cos (ra);
  pole[1] = sin (dec);
  pole[2] = -cos (dec) * sin (ra);
  u[0] = pole[1]; u[1] = -pole[0]; u[2] = 0.0;   /* pole x Z */
  v_norm (u);
  v_cross (pole, u, v);
  for (i = 0; i <= SEG; i++)
    {
      double t = 2.0 * M_PI * i / SEG, c = cos (t), s = sin (t);
      for (k = 0; k < 3; k++)
        {
          double d = c * u[k] + s * v[k];
          verts[i * 6 + k] = (gfloat) (d * radius * (double) RING_INNER);
          /* The chord of the outer edge must still cover the circle. */
          verts[i * 6 + 3 + k] =
            (gfloat) (d * radius * (double) RING_OUTER / cos (M_PI / SEG));
        }
    }
  for (i = 0; i < SEG; i++)
    {
      guint16 a = (guint16) (i * 2);
      guint16 *q = idx + i * 6;
      q[0] = a; q[1] = (guint16) (a + 1); q[2] = (guint16) (a + 3);
      q[3] = a; q[4] = (guint16) (a + 3); q[5] = (guint16) (a + 2);
    }
  mesh = grl_mesh_new_custom (verts, (SEG + 1) * 2, NULL, idx, SEG * 6);
  if (!mesh) return;
  model = grl_model_new_from_mesh (mesh);
  g_object_unref (mesh);
  if (!model) return;
  b = g_new0 (GnuseyeBody, 1);
  b->r = r;
  b->model = model;
  b->shader = grl_shader_new_from_memory (s_vs, s_ring_fs, NULL);
  model_use_shader (model, b->shader);
  set_3f (b->shader, "span", (float) radius, (float) radius * RING_INNER,
          (float) radius * RING_OUTER);
  body_sun (b->shader);
  b->tex = cmacs_gnuseye_tex_new ();
  cmacs_gnuseye_tex_set_changed (b->tex, body_map_changed, b);
  g_object_set_data_full (G_OBJECT (model), "gnuseye-body", b,
                          gnuseye_body_free);
  if (!cmacs_gnuseye_tex_load (b->tex, s_ring_path, s_look.max_texture,
                               CMACS_GNUSEYE_TEX_RING))
    {
      g_object_unref (model);
      return;
    }
  cmacs_libregnum_render_ctx_shell_set (r, "ring", model, x, y, z,
                                        FALSE, TRUE);
}

/* The Sun's glow. */
static void
build_glow (CmacsLibregnumRenderCtx *r, double radius,
            double x, double y, double z)
{
  GrlModel *model = sphere_model (radius * 2.05, 32, 64);
  GrlShader *sh;

  if (!model) return;
  sh = grl_shader_new_from_memory (s_vs, s_halo_fs, NULL);
  model_use_shader (model, sh);
  set_2f (sh, "size", (float) radius, 1.0f);
  set_4f (sh, "glow", 1.0f, 0.62f, 0.24f, 0.85f);
  if (sh)
    g_object_set_data_full (G_OBJECT (model), "gnuseye-shader", sh,
                            g_object_unref);
  cmacs_libregnum_render_ctx_shell_set (r, "glow", model, x, y, z,
                                        TRUE, TRUE);
}

gboolean
cmacs_gnuseye_set_body (CmacsLibregnumRenderCtx *r, const char *key,
                        double lat, double lon, double alt_m,
                        double radius, unsigned int rgba,
                        const char *texture_path)
{
  GnuseyeBody *b;
  GrlModel *model;
  double x, y, z;
  gboolean is_sun;
  guint i;

  if (!r || !key || radius <= 0.0) return FALSE;
  gxyz (lat, lon, alt_m, &x, &y, &z);
  is_sun = strstr (key, "sun") != NULL;

  /* The model exists: it moved, and may have a better map. */
  if (cmacs_libregnum_render_ctx_body_model_update (r, key, x, y, z))
    {
      model = cmacs_libregnum_render_ctx_body_model_get (r, key);
      b = model ? g_object_get_data (G_OBJECT (model), "gnuseye-body") : NULL;
      if (b)
        {
          body_sun (b->shader);
          if (texture_path
              && g_strcmp0 (texture_path, cmacs_gnuseye_tex_path (b->tex)))
            cmacs_gnuseye_tex_load (b->tex, texture_path, s_look.max_texture,
                                    CMACS_GNUSEYE_TEX_COLOR);
        }
      if (is_sun)
        cmacs_libregnum_render_ctx_shell_move (r, "glow", x, y, z);
      else if (strstr (key, "saturn")
               && !cmacs_libregnum_render_ctx_shell_move (r, "ring", x, y, z))
        build_ring (r, radius, x, y, z);
      return TRUE;
    }

  if (!texture_path || !*texture_path) return FALSE;
  model = sphere_model (radius, 64, 128);
  if (!model) return FALSE;
  b = g_new0 (GnuseyeBody, 1);
  b->r = r;
  b->model = model;
  b->shader = grl_shader_new_from_memory (s_vs, s_body_fs, NULL);
  model_use_shader (model, b->shader);
  /* Its own colour, lit, until the map is there. */
  set_4f (b->shader, "plain", (float) ((rgba >> 24) & 0xff) / 255.0f,
          (float) ((rgba >> 16) & 0xff) / 255.0f,
          (float) ((rgba >> 8) & 0xff) / 255.0f, 1.0f);
  set_f (b->shader, "star", is_sun ? 1.0f : 0.0f);
  body_sun (b->shader);
  for (i = 0; i < G_N_ELEMENTS (s_body_rim); i++)
    if (strstr (key, s_body_rim[i].name))
      set_4f (b->shader, "rim", s_body_rim[i].rim[0], s_body_rim[i].rim[1],
              s_body_rim[i].rim[2], s_body_rim[i].rim[3]);
  b->tex = cmacs_gnuseye_tex_new ();
  cmacs_gnuseye_tex_set_changed (b->tex, body_map_changed, b);
  g_object_set_data_full (G_OBJECT (model), "gnuseye-body", b,
                          gnuseye_body_free);
  if (!cmacs_gnuseye_tex_load (b->tex, texture_path, s_look.max_texture,
                               CMACS_GNUSEYE_TEX_COLOR))
    {
      g_object_unref (model);
      return FALSE;
    }
  cmacs_libregnum_render_ctx_body_model_add (r, key, model, x, y, z);
  cmacs_libregnum_render_ctx_body_model_set_radius (r, key, radius);
  if (is_sun) build_glow (r, radius, x, y, z);
  else if (strstr (key, "saturn")) build_ring (r, radius, x, y, z);
  return TRUE;
}

void
cmacs_gnuseye_clear_bodies (CmacsLibregnumRenderCtx *r)
{
  cmacs_libregnum_render_ctx_clear_body_models (r);
  cmacs_libregnum_render_ctx_shell_set (r, "glow", NULL, 0, 0, 0, TRUE, TRUE);
  cmacs_libregnum_render_ctx_shell_set (r, "ring", NULL, 0, 0, 0, FALSE, TRUE);
}

/* Maps still being decoded or uploaded. */
int
cmacs_gnuseye_maps_pending (void)
{
  return cmacs_gnuseye_tex_loads_pending ();
}

/* Convert any gdk-pixbuf-readable image (notably JPEG planet maps -- the
 * vendored raylib is built without JPG support) to PNG for GrlImage. */
gboolean
cmacs_gnuseye_convert_image_to_png (const char *src, const char *dst)
{
  if (!src || !dst) return FALSE;
  g_autoptr (GError) err = NULL;
  GdkPixbuf *pb = gdk_pixbuf_new_from_file (src, &err);
  if (!pb)
    {
      g_warning ("gnuseye: cannot read %s: %s", src,
                 err ? err->message : "?");
      return FALSE;
    }
  gboolean ok = gdk_pixbuf_save (pb, dst, "png", &err, NULL);
  if (!ok)
    g_warning ("gnuseye: cannot write %s: %s", dst,
               err ? err->message : "?");
  g_object_unref (pb);
  return ok;
}

#endif /* HAVE_CMACS_GNUSEYE */
