/* cmacs-gnuseye-lines.c --- GNU's Eye line batches (render half).
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * The map is some thirty thousand line segments and a busy sky adds
 * thousands more.  As one LrgLine3D each that was a GObject and an
 * immediate-mode call per segment per frame, one hard pixel wide, and
 * where the globe turns away the whole of northern Canada piled up on the
 * limb.  Here all segments of a kind are one vertex buffer and one draw:
 * every segment is a quad the vertex shader opens up to a width in
 * PIXELS, its edge is smoothed in the fragment shader, and lines on the
 * surface fade out as it turns edge-on.
 *
 * Translation-unit firewall: a render-half TU -- <libregnum.h>, never
 * lisp.h. */

#include <config.h>

#ifdef HAVE_CMACS_GNUSEYE

#include "cmacs-gnuseye-globe.h"

#include <libregnum.h>
#include <raylib.h>
#include <raymath.h>
#include <rlgl.h>
#include <glib.h>
#include <string.h>

#include <GL/gl.h>

#include "cmacs-gnuseye-render-internal.h"

typedef struct
{
  float  pos[3];        /* this end */
  float  other[3];      /* the other end */
  float  side[2];       /* -1/+1 across; +1 at the start, -1 at the end */
  guint8 rgba[4];
  float  style[4];      /* width px, fade distance, surface, trail */
} LineVert;

static const char *s_line_vs =
  "#version 330\n"
  "in vec3 vertexPosition;\n"
  "in vec2 vertexTexCoord;\n"
  "in vec3 vertexNormal;\n"             /* the other end */
  "in vec4 vertexColor;\n"
  "in vec4 vertexTangent;\n"            /* style */
  "uniform mat4 mvp;\n"
  "uniform vec3 camPos;\n"
  "uniform vec2 viewport;\n"
  "out vec4 color;\n"
  "out vec2 edge;\n"
  "void main(){\n"
  "  vec4 a = mvp*vec4(vertexPosition,1.0);\n"
  "  vec4 b = mvp*vec4(vertexNormal,1.0);\n"
  /* An end behind the eye has no place on the screen: pull it forward. */
  "  if (a.w < 0.01) a = mix(b, a, clamp((b.w-0.01)/max(b.w-a.w,1e-6),0.0,1.0));\n"
  "  vec2 pa = a.xy/a.w*viewport*0.5;\n"
  "  vec2 pb = b.xy/max(b.w,0.01)*viewport*0.5;\n"
  "  vec2 d = (pb-pa)*vertexTexCoord.y;\n"
  "  float l = length(d);\n"
  "  d = l > 1e-4 ? d/l : vec2(1.0,0.0);\n"
  "  float w = vertexTangent.x;\n"
  "  float h = w*0.5 + 1.0;\n"          /* a pixel of room for the soft edge */
  "  a.xy += vec2(-d.y,d.x)*vertexTexCoord.x*h*2.0/viewport*a.w;\n"
  "  edge = vec2(vertexTexCoord.x*h, w*0.5);\n"
  "  color = vertexColor;\n"
  "  float dist = length(camPos);\n"
  "  if (vertexTangent.y > 0.0)\n"
  "    color.a *= 1.0 - smoothstep(vertexTangent.y*0.8, vertexTangent.y, dist);\n"
  "  if (vertexTangent.z > 0.5) {\n"
  "    vec3 n = normalize(vertexPosition);\n"
  "    vec3 v = normalize(camPos-vertexPosition);\n"
  "    color.a *= smoothstep(0.02, 0.35, dot(n,v));\n"
  "  } else if (vertexTangent.w > 0.5) {\n"
  /* A trail round the globe: what is past the limb, on the far side, is
   * only hinted at, or an orbit reads as a hoop in front of the Earth. */
  "    float limb = clamp(length(vertexPosition)/dist, 0.0, 0.98);\n"
  "    color.a *= mix(0.10, 1.0, smoothstep(limb-0.10, limb+0.16,\n"
  "                   dot(normalize(vertexPosition), normalize(camPos))));\n"
  "  }\n"
  "  if (color.a < 0.004) a = vec4(2.0,2.0,2.0,1.0);\n"   /* clipped */
  "  gl_Position = a;\n"
  "}\n";
static const char *s_line_fs =
  "#version 330\n"
  "in vec4 color;\n"
  "in vec2 edge;\n"
  "out vec4 finalColor;\n"
  "void main(){\n"
  "  float cover = clamp(edge.y + 0.5 - abs(edge.x), 0.0, 1.0);\n"
  "  cover *= min(edge.y*2.0, 1.0);\n"  /* thinner than a pixel = fainter */
  "  finalColor = vec4(color.rgb, color.a*cover);\n"
  "}\n";

/* One shader for every batch, made with the first and never dropped: the
 * GL context is the process's own. */
static GrlShader *s_shader;
static int s_loc_mvp, s_loc_cam, s_loc_view;

#define GNUSEYE_TYPE_LINES (gnuseye_lines_get_type ())
G_DECLARE_FINAL_TYPE (GnuseyeLines, gnuseye_lines, GNUSEYE, LINES, GObject)

struct _GnuseyeLines
{
  GObject  parent_instance;
  GArray  *verts;               /* LineVert, four a segment; until uploaded */
  guint    n_segs;
  guint    gl_segs;             /* segments in the GL buffers */
  guint    vao, vbo, ebo;
};

static void gnuseye_lines_drawable_init (LrgDrawableInterface *iface);

G_DEFINE_FINAL_TYPE_WITH_CODE (GnuseyeLines, gnuseye_lines, G_TYPE_OBJECT,
                               G_IMPLEMENT_INTERFACE
                                 (LRG_TYPE_DRAWABLE,
                                  gnuseye_lines_drawable_init))

static void
gnuseye_lines_drop_gl (GnuseyeLines *self)
{
  if (self->vao) rlUnloadVertexArray (self->vao);
  if (self->vbo) rlUnloadVertexBuffer (self->vbo);
  if (self->ebo) rlUnloadVertexBuffer (self->ebo);
  self->vao = self->vbo = self->ebo = 0;
  self->gl_segs = 0;
}

static void
gnuseye_lines_finalize (GObject *object)
{
  GnuseyeLines *self = GNUSEYE_LINES (object);

  gnuseye_lines_drop_gl (self);
  g_array_free (self->verts, TRUE);
  G_OBJECT_CLASS (gnuseye_lines_parent_class)->finalize (object);
}

static void
gnuseye_lines_class_init (GnuseyeLinesClass *klass)
{
  G_OBJECT_CLASS (klass)->finalize = gnuseye_lines_finalize;
}

static void
gnuseye_lines_init (GnuseyeLines *self)
{
  self->verts = g_array_new (FALSE, FALSE, sizeof (LineVert));
}

static gboolean
line_shader (void)
{
  Shader *sh;

  if (s_shader) return TRUE;
  s_shader = grl_shader_new_from_memory (s_line_vs, s_line_fs, NULL);
  if (!s_shader) return FALSE;
  sh = (Shader *) grl_shader_get_handle (s_shader);
  s_loc_mvp  = rlGetLocationUniform (sh->id, "mvp");
  s_loc_cam  = rlGetLocationUniform (sh->id, "camPos");
  s_loc_view = rlGetLocationUniform (sh->id, "viewport");
  return TRUE;
}

/* (Re)build the GL buffers from the vertices.  All of them stay in memory
 * too, because the map arrives file by file and each one appends. */
static void
gnuseye_lines_upload (GnuseyeLines *self)
{
  guint32 *idx;
  guint i;

  gnuseye_lines_drop_gl (self);
  idx = g_new (guint32, (gsize) self->n_segs * 6);
  for (i = 0; i < self->n_segs; i++)
    {
      guint32 v = i * 4, *q = idx + (gsize) i * 6;
      q[0] = v; q[1] = v + 1; q[2] = v + 2;
      q[3] = v + 2; q[4] = v + 1; q[5] = v + 3;
    }
  self->vao = rlLoadVertexArray ();
  rlEnableVertexArray (self->vao);
  self->vbo = rlLoadVertexBuffer (self->verts->data,
                                  (int) (self->verts->len * sizeof (LineVert)),
                                  false);
  rlSetVertexAttribute (0, 3, RL_FLOAT, false, sizeof (LineVert),
                        (int) G_STRUCT_OFFSET (LineVert, pos));
  rlEnableVertexAttribute (0);
  rlSetVertexAttribute (1, 2, RL_FLOAT, false, sizeof (LineVert),
                        (int) G_STRUCT_OFFSET (LineVert, side));
  rlEnableVertexAttribute (1);
  rlSetVertexAttribute (2, 3, RL_FLOAT, false, sizeof (LineVert),
                        (int) G_STRUCT_OFFSET (LineVert, other));
  rlEnableVertexAttribute (2);
  rlSetVertexAttribute (3, 4, RL_UNSIGNED_BYTE, true, sizeof (LineVert),
                        (int) G_STRUCT_OFFSET (LineVert, rgba));
  rlEnableVertexAttribute (3);
  rlSetVertexAttribute (4, 4, RL_FLOAT, false, sizeof (LineVert),
                        (int) G_STRUCT_OFFSET (LineVert, style));
  rlEnableVertexAttribute (4);
  self->ebo = rlLoadVertexBufferElement
    (idx, (int) (self->n_segs * 6 * sizeof (guint32)), false);
  rlDisableVertexArray ();
  g_free (idx);
  self->gl_segs = self->n_segs;
}

static void
gnuseye_lines_draw (LrgDrawable *drawable, gfloat delta)
{
  GnuseyeLines *self = GNUSEYE_LINES (drawable);
  Matrix view, proj, inv;
  float cam[3], size[2];
  GLint vp[4] = { 0, 0, 0, 0 };

  (void) delta;
  if (self->n_segs == 0 || !line_shader ()) return;
  rlDrawRenderBatchActive ();
  if (self->gl_segs != self->n_segs) gnuseye_lines_upload (self);

  view = rlGetMatrixModelview ();
  proj = rlGetMatrixProjection ();
  inv = MatrixInvert (view);
  cam[0] = inv.m12; cam[1] = inv.m13; cam[2] = inv.m14;
  glGetIntegerv (GL_VIEWPORT, vp);
  size[0] = (float) MAX (vp[2], 1);
  size[1] = (float) MAX (vp[3], 1);

  /* The frame's alpha stays 1: see ctx_draw_shells. */
  rlSetBlendFactorsSeparate (RL_SRC_ALPHA, RL_ONE_MINUS_SRC_ALPHA,
                             RL_ZERO, RL_ONE, RL_FUNC_ADD, RL_FUNC_ADD);
  rlSetBlendMode (RL_BLEND_CUSTOM_SEPARATE);
  rlDisableDepthMask ();
  rlDisableBackfaceCulling ();
  /* Only now: rlSetBlendMode flushes the batch, and that unbinds the
   * program. */
  rlEnableShader (((Shader *) grl_shader_get_handle (s_shader))->id);
  rlSetUniformMatrix (s_loc_mvp, MatrixMultiply (view, proj));
  rlSetUniform (s_loc_cam, cam, RL_SHADER_UNIFORM_VEC3, 1);
  rlSetUniform (s_loc_view, size, RL_SHADER_UNIFORM_VEC2, 1);
  if (rlEnableVertexArray (self->vao))
    {
      glDrawElements (GL_TRIANGLES, (GLsizei) (self->gl_segs * 6),
                      GL_UNSIGNED_INT, NULL);
      rlDisableVertexArray ();
    }
  rlEnableBackfaceCulling ();
  rlEnableDepthMask ();
  rlSetBlendMode (RL_BLEND_ALPHA);
  rlDisableShader ();
}

static void
gnuseye_lines_drawable_init (LrgDrawableInterface *iface)
{
  iface->draw = gnuseye_lines_draw;
}

/* The batch each kind of line is being added to.  Weak: clearing the
 * drawables frees it, and the next line starts a new one. */
static GnuseyeLines *s_batch[2];
static CmacsLibregnumRenderCtx *s_batch_ctx[2];

void
cmacs_gnuseye_line (CmacsLibregnumRenderCtx *r, gboolean persistent,
                    double x0, double y0, double z0,
                    double x1, double y1, double z1,
                    guint32 rgba, float width, float fade,
                    CmacsGnuseyeLineKind kind)
{
  int k = persistent ? 1 : 0, i;
  GnuseyeLines *b;
  float p[2][3];

  if (!r) return;
  if (!s_batch[k] || s_batch_ctx[k] != r)
    {
      if (s_batch[k])
        g_object_remove_weak_pointer (G_OBJECT (s_batch[k]),
                                      (gpointer *) &s_batch[k]);
      s_batch[k] = g_object_new (GNUSEYE_TYPE_LINES, NULL);
      s_batch_ctx[k] = r;
      g_object_add_weak_pointer (G_OBJECT (s_batch[k]),
                                 (gpointer *) &s_batch[k]);
      if (persistent)
        cmacs_libregnum_render_ctx_add_static_drawable (r, s_batch[k]);
      else
        cmacs_libregnum_render_ctx_add_drawable (r, s_batch[k]);
    }
  b = s_batch[k];
  p[0][0] = (float) x0; p[0][1] = (float) y0; p[0][2] = (float) z0;
  p[1][0] = (float) x1; p[1][1] = (float) y1; p[1][2] = (float) z1;
  for (i = 0; i < 4; i++)
    {
      LineVert v = { 0 };
      int end = i >> 1;
      memcpy (v.pos, p[end], sizeof v.pos);
      memcpy (v.other, p[1 - end], sizeof v.other);
      v.side[0] = (i & 1) ? 1.0f : -1.0f;
      v.side[1] = end ? -1.0f : 1.0f;
      v.rgba[0] = (guint8) (rgba >> 24);
      v.rgba[1] = (guint8) (rgba >> 16);
      v.rgba[2] = (guint8) (rgba >> 8);
      v.rgba[3] = (guint8) rgba;
      v.style[0] = width;
      v.style[1] = fade;
      v.style[2] = kind == CMACS_GNUSEYE_LINE_SURFACE ? 1.0f : 0.0f;
      v.style[3] = kind == CMACS_GNUSEYE_LINE_TRAIL ? 1.0f : 0.0f;
      g_array_append_val (b->verts, v);
    }
  b->n_segs++;
}

#endif /* HAVE_CMACS_GNUSEYE */
