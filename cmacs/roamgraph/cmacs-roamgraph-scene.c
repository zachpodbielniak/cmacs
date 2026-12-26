/* cmacs-roamgraph-scene.c --- libregnum render half of the roam graph.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Turns a CmacsGraph into libregnum drawables plus node-table
 * entries on a CmacsLibregnumRenderCtx.
 *
 * Translation-unit firewall: this file includes <libregnum.h> (and
 * therefore raylib.h), whose `Color' struct clashes with cmacs's
 * pgtkgui.h `Color' typedef, so it CANNOT include lisp.h/frame.h/
 * buffer.h.  It talks to cmacs only through the plain-C
 * cmacs-libregnum-render.h API, exactly like the scene-*.c builders
 * and cmacs-gnuseye-globe.c. */

#include <config.h>

#ifdef HAVE_CMACS_ROAMGRAPH

#include "cmacs-roamgraph-scene.h"
#include "cmacs-graphcore-layout.h"

#include <libregnum.h>
#include <glib.h>
#include <math.h>
#include <string.h>

/* Hard caps on emitted drawables.  A node costs one sphere, an edge
 * one line.
 *
 * Separate budgets, deliberately not one shared cap.
 *
 * These used to be a single 12000-drawable budget consumed edges-first.
 * On a dense graph the edges exhausted it before a single sphere was
 * emitted, so the view came up with every link drawn and NO nodes --
 * silently, because nothing overflowed or errored.  Nodes are the
 * content; edges are the garnish.  Giving each its own ceiling is what
 * fixes it -- edges are still emitted first, because that is what makes
 * them render BEHIND the nodes they join, and with separate budgets
 * they can no longer starve the nodes by doing so. */
#define ROAM_MAX_NODE_DRAWABLES 12000
#define ROAM_MAX_EDGE_DRAWABLES 24000

/* Edge alpha at rest: ROAM_EDGE_ALPHA for a small graph, then falling
 * with the number of edges to a floor.  At a few thousand the links are
 * texture, not information, and a solid web hides the nodes. */
#define ROAM_EDGE_ALPHA 150
#define ROAM_EDGE_FULL  60
#define ROAM_EDGE_FLOOR 24
#define ROAM_EDGE_WIDTH 1.45f

static guint8
edge_rest_alpha (guint m)
{
  double a = (double) ROAM_EDGE_ALPHA;
  if (m > ROAM_EDGE_FULL)
    a *= pow ((double) ROAM_EDGE_FULL / (double) m, 0.19);
  return (guint8) CLAMP (a, (double) ROAM_EDGE_FLOOR,
                         (double) ROAM_EDGE_ALPHA);
}

/* A note with this many links is a landmark: labelled for good, lit from
 * inside, with a halo in its own colour. */
#define ROAM_HUB_DEGREE 12

/* How large a note is drawn and picked, from its number of links.  By
 * AREA, which is how the eye compares discs: a note with four times the
 * links looks four times the size.  The store's own radius goes by the
 * logarithm, which makes a hub of sixty hardly larger than a note with
 * six, and is small beside the three units the solver leaves between
 * notes: a whole graph on one screen was a cloud of specks. */
static float
node_radius (const CmacsGraphNode *nd)
{
  return (float) (0.22 + 0.14 * sqrt ((double) MIN (nd->edge_count, 90u)));
}

/* Vertical field of view, in degrees, for both views.  Narrow enough
 * that the flat view reads as flat without being orthographic (see
 * cmacs_roamgraph_scene_set_projection for why it is not). */
#define ROAM_FOV 40.0

/* ── Retained scene indices ────────────────────────────────────────
 * Nodes are lit balls and edges are links, both plain arrays in the
 * render context, addressed by index: a position or colour change is a
 * store, never a rebuild.
 *
 * node_emit is the graph's order to the scene's, or -1 when the node was
 * not emitted (invisible, or past its budget).  Not a convenience: the
 * two orders diverge the moment anything is skipped, and reading node
 * flags with a graph index then recolours the wrong balls.
 *
 * Keyed by render context so several graph buffers can coexist. */

typedef struct
{
  GArray    *node_emit;     /* gint32 per graph node: scene node */
  GArray    *node_orb;      /* gint32 per graph node: its ball */
  GArray    *node_glow;     /* gint32 per graph node: its halo, or -1 */
  GArray    *edge_link;     /* gint32 per graph edge: its link, or -1 */
  gboolean   flat;
} SceneState;

static GHashTable *s_states;    /* CmacsLibregnumRenderCtx* -> SceneState* */

static void
scene_state_free (gpointer p)
{
  SceneState *st = p;

  if (!st) return;
  g_array_free (st->node_emit, TRUE);
  g_array_free (st->node_orb, TRUE);
  g_array_free (st->node_glow, TRUE);
  g_array_free (st->edge_link, TRUE);
  g_free (st);
}

static SceneState *
scene_state (CmacsLibregnumRenderCtx *r, gboolean create)
{
  SceneState *st;

  if (!r) return NULL;
  if (!s_states)
    {
      if (!create) return NULL;
      s_states = g_hash_table_new_full (NULL, NULL, NULL, scene_state_free);
    }
  st = g_hash_table_lookup (s_states, r);
  if (!st && create)
    {
      st = g_new0 (SceneState, 1);
      st->node_emit = g_array_new (FALSE, FALSE, sizeof (gint32));
      st->node_orb  = g_array_new (FALSE, FALSE, sizeof (gint32));
      st->node_glow = g_array_new (FALSE, FALSE, sizeof (gint32));
      st->edge_link = g_array_new (FALSE, FALSE, sizeof (gint32));
      g_hash_table_insert (s_states, r, st);
    }
  return st;
}

/* Forget everything about R.  The table is keyed by the context's
   ADDRESS, and a freed context's address is what the allocator hands the
   next one: a state left behind would be inherited, indices and all, by a
   view that never made it.  */
void
cmacs_roamgraph_scene_reset (CmacsLibregnumRenderCtx *r)
{
  if (!r || !s_states) return;
  g_hash_table_remove (s_states, r);
}

/* ── Colours ──────────────────────────────────────────────────────── */

static void
unpack_rgba (guint32 rgba, guint8 *cr, guint8 *cg, guint8 *cb, guint8 *ca)
{
  *cr = (guint8) ((rgba >> 24) & 0xFF);
  *cg = (guint8) ((rgba >> 16) & 0xFF);
  *cb = (guint8) ((rgba >>  8) & 0xFF);
  *ca = (guint8) (rgba & 0xFF);
  if (*ca == 0) *ca = 255;      /* an unset alpha means opaque, not invisible */
}

/* A note's colour, muted toward a cool grey, for its end of a link. */
static guint32
edge_tint (guint32 rgba, guint8 alpha)
{
  guint8 cr, cg, cb, ca;

  unpack_rgba (rgba ? rgba : 0x7FA8D8FFu, &cr, &cg, &cb, &ca);
  cr = (guint8) (((int) cr * 4 + 165) / 5);
  cg = (guint8) (((int) cg * 4 + 175) / 5);
  cb = (guint8) (((int) cb * 4 + 205) / 5);
  return ((guint32) cr << 24) | ((guint32) cg << 16) | ((guint32) cb << 8)
         | alpha;
}

/* An edge's colours at ALPHA: each end in its own note's.  Links inside
 * one PARA bucket then read as that bucket's colour and cross-bucket ones
 * run from one to the other, which makes the structure legible without
 * drawing anything extra.  Similarity edges keep their own violet so they
 * are never mistaken for a link the user actually wrote.  One function:
 * the build pass and the flag pass must agree. */
static void
edge_colors (CmacsGraphEdge *e, CmacsGraphNode *a, CmacsGraphNode *b,
             guint8 alpha, guint32 *ca, guint32 *cb)
{
  if (e->kind == CMACS_GRAPH_EDGE_SIM)
    {
      *ca = *cb = 0x966ED200u | alpha;
      return;
    }
  *ca = edge_tint (a->rgba, alpha);
  *cb = edge_tint (b->rgba, alpha);
}

/* Put edge I's link where its notes are, slightly bowed: two links that
 * would lie on one line then do not. */
static void
place_link (CmacsLibregnumRenderCtx *r, SceneState *st, CmacsGraph *g,
            guint i)
{
  CmacsGraphEdge *e = cmacs_graph_edge (g, i);
  gint32 link = g_array_index (st->edge_link, gint32, i);
  CmacsGraphNode *a, *b;
  float pa[3], pb[3], pc[3], dx, dy;

  if (!e || link < 0) return;
  a = cmacs_graph_node (g, e->a);
  b = cmacs_graph_node (g, e->b);
  if (!a || !b) return;
  pa[0] = a->x; pa[1] = a->y; pa[2] = a->z;
  pb[0] = b->x; pb[1] = b->y; pb[2] = b->z;
  dx = b->x - a->x;
  dy = b->y - a->y;
  pc[0] = 0.5f * (a->x + b->x) - 0.09f * dy;
  pc[1] = 0.5f * (a->y + b->y) + 0.09f * dx;
  pc[2] = 0.5f * (a->z + b->z);
  cmacs_libregnum_render_ctx_move_link (r, link, pa, pb, pc);
}

/* ── Build ────────────────────────────────────────────────────────── */

/* How much light a note has inside, by its links: a hub is a lamp, and
   what is well linked glimmers on the way there. */
static float
node_light (const CmacsGraphNode *nd)
{
  float t;

  if (nd->edge_count >= ROAM_HUB_DEGREE) return 1.0f;
  t = (float) nd->edge_count / (float) ROAM_HUB_DEGREE;
  return 0.75f * t * t;
}

static void
fill_minus_one (GArray *a, guint n)
{
  guint i;
  g_array_set_size (a, n);
  for (i = 0; i < n; i++) g_array_index (a, gint32, i) = -1;
}

guint
cmacs_roamgraph_scene_build (CmacsLibregnumRenderCtx *r, CmacsGraph *g,
                             int dims)
{
  SceneState *st;
  guint n, m, i, emitted = 0, n_edges = 0;

  if (!r || !g) return 0;

  st = scene_state (r, TRUE);
  st->flat = (dims == 2);

  /* clear_drawables clears the node table; the rest are lists of their
     own, and one left out would keep every previous build's copies. */
  cmacs_libregnum_render_ctx_clear_drawables (r);
  cmacs_libregnum_render_ctx_clear_orbs (r);
  cmacs_libregnum_render_ctx_clear_links (r);
  cmacs_libregnum_render_ctx_clear_billboards (r);

  n = cmacs_graph_n_nodes (g);
  m = cmacs_graph_n_edges (g);
  fill_minus_one (st->node_emit, n);
  fill_minus_one (st->node_orb, n);
  fill_minus_one (st->node_glow, n);
  fill_minus_one (st->edge_link, m);

  /* The renderer draws links after the solid geometry and tests them
     against it, so they pass behind the notes in front of them. */
  for (i = 0; i < m && n_edges < ROAM_MAX_EDGE_DRAWABLES; i++)
    {
      CmacsGraphEdge *e = cmacs_graph_edge (g, i);
      CmacsGraphNode *a = cmacs_graph_node (g, e->a);
      CmacsGraphNode *b = cmacs_graph_node (g, e->b);
      float at[3] = { 0.0f, 0.0f, 0.0f };
      guint32 ca, cb;
      gint link;

      if (!a || !b || !a->visible || !b->visible) continue;
      edge_colors (e, a, b, edge_rest_alpha (m), &ca, &cb);
      link = cmacs_libregnum_render_ctx_add_link (r, at, at, NULL,
                                                  ROAM_EDGE_WIDTH, ca, cb,
                                                  FALSE);
      if (link < 0) break;
      g_array_index (st->edge_link, gint32, i) = link;
      place_link (r, st, g, i);
      n_edges++;
    }

  /* Nodes.  One ball and one node-table entry each; the node-table
     `path' is the org-roam id, because the numeric scene id is
     insertion order and is stale the moment the scene is rebuilt --
     the pick dispatch resolves by string. */
  for (i = 0; i < n && emitted < ROAM_MAX_NODE_DRAWABLES; i++)
    {
      CmacsGraphNode *nd = cmacs_graph_node (g, i);
      gboolean hub;
      guint8 cr, cg, cb, ca;
      guint32 rgba;
      guint id;
      gint orb;
      float rad;

      if (!nd || !nd->visible) continue;
      hub = nd->edge_count >= ROAM_HUB_DEGREE;
      rad = node_radius (nd);
      unpack_rgba (nd->rgba ? nd->rgba : 0x7FA8D8FFu, &cr, &cg, &cb, &ca);
      rgba = ((guint32) cr << 24) | ((guint32) cg << 16)
             | ((guint32) cb << 8);

      orb = cmacs_libregnum_render_ctx_add_orb
              (r, nd->x, nd->y, nd->z, rad, rgba | ca,
               hub ? CMACS_LIBREGNUM_ORB_LOD_HIGH
                   : (n < 1500 || nd->edge_count >= 4)
                     ? CMACS_LIBREGNUM_ORB_LOD_MED
                     : CMACS_LIBREGNUM_ORB_LOD_LOW);
      if (orb < 0)
        {
          /* No lit pass on this GPU: a plain sphere, which is a flat
             disc of colour but is there. */
          LrgSphere3D *s = lrg_sphere3d_new_at (nd->x, nd->y, nd->z, rad);
          g_autoptr (GrlColor) col = grl_color_new (cr, cg, cb, ca);
          lrg_shape_set_color (LRG_SHAPE (s), col);
          cmacs_libregnum_render_ctx_add_drawable (r, s);
        }
      else
        cmacs_libregnum_render_ctx_set_orb_material (r, orb, 0.0f,
                                                     node_light (nd));
      g_array_index (st->node_orb, gint32, i) = orb;
      if (hub)
        g_array_index (st->node_glow, gint32, i) =
          cmacs_libregnum_render_ctx_add_billboard_glow
            (r, nd->x, nd->y, nd->z, rad * 4.6f, rgba | 52u);

      id = cmacs_libregnum_render_ctx_add_node (r, nd->id, nd->title,
                                                FALSE, nd->level, -1,
                                                nd->x, nd->y, nd->z,
                                                rad, rad, rad);
      g_array_index (st->node_emit, gint32, i) = (gint32) id;
      /* Ordinary nodes label on hover; hubs are permanent landmarks so
         the map is readable without pointing at anything. */
      cmacs_libregnum_render_ctx_set_node_label_mode
        (r, (gint) id, hub ? CMACS_LIBREGNUM_LABEL_ALWAYS
                           : CMACS_LIBREGNUM_LABEL_HOVER);
      emitted++;
    }

  return emitted;
}

void
cmacs_roamgraph_scene_sync_positions (CmacsLibregnumRenderCtx *r,
                                      CmacsGraph *g)
{
  SceneState *st = scene_state (r, FALSE);
  guint n, m, i;

  if (!st || !g) return;
  n = MIN (cmacs_graph_n_nodes (g), st->node_emit->len);
  m = MIN (cmacs_graph_n_edges (g), st->edge_link->len);

  for (i = 0; i < m; i++)
    place_link (r, st, g, i);

  for (i = 0; i < n; i++)
    {
      CmacsGraphNode *nd = cmacs_graph_node (g, i);
      gint32 id = g_array_index (st->node_emit, gint32, i);

      if (!nd || id < 0) continue;
      cmacs_libregnum_render_ctx_move_orb
        (r, g_array_index (st->node_orb, gint32, i), nd->x, nd->y, nd->z);
      cmacs_libregnum_render_ctx_move_billboard
        (r, g_array_index (st->node_glow, gint32, i), nd->x, nd->y, nd->z);
      /* Keep the pick box under the ball; otherwise clicking lands on
         wherever the node used to be. */
      cmacs_libregnum_render_ctx_move_node (r, id, nd->x, nd->y, nd->z);
    }
}

/* ── Highlighting ─────────────────────────────────────────────────
 * Recolour from the render context's per-node flags, in place: a search
 * keystroke must not rebuild a few thousand nodes. */

/* Brighten a channel toward white without washing out its hue. */
static guint8
bump (guint8 c)
{
  int v = (int) c + (255 - (int) c) / 2;
  return (guint8) MIN (255, v);
}

/* Node flags for GRAPH index I, resolved through the emission map.
   0 when the node was not emitted -- it has no scene entry to carry
   flags, and reading some other node's would be worse than nothing. */
static guint
emitted_node_flags (CmacsLibregnumRenderCtx *r, SceneState *st, guint i)
{
  gint32 e;

  if (!st->node_emit || i >= st->node_emit->len) return 0;
  e = g_array_index (st->node_emit, gint32, i);
  if (e < 0) return 0;
  return cmacs_libregnum_render_ctx_get_node_flags (r, e);
}

void
cmacs_roamgraph_scene_apply_flags (CmacsLibregnumRenderCtx *r,
                                   CmacsGraph *g)
{
  SceneState *st = scene_state (r, FALSE);
  guint n, m, i;
  gint sel, hov;
  gboolean any_match = FALSE;

  if (!st || !g) return;

  n = MIN (cmacs_graph_n_nodes (g), st->node_emit->len);
  m = MIN (cmacs_graph_n_edges (g), st->edge_link->len);
  sel = cmacs_libregnum_render_ctx_get_selected (r);
  hov = cmacs_libregnum_render_ctx_get_hovered (r);

  for (i = 0; i < n; i++)
    if (emitted_node_flags (r, st, i) & CMACS_LIBREGNUM_NODE_MATCH)
      { any_match = TRUE; break; }

  for (i = 0; i < n; i++)
    {
      CmacsGraphNode *nd = cmacs_graph_node (g, i);
      gint32 id = g_array_index (st->node_emit, gint32, i);
      gint32 orb = g_array_index (st->node_orb, gint32, i);
      gint32 glow = g_array_index (st->node_glow, gint32, i);
      guint flags;
      guint8 cr, cg, cb, ca;
      float shine = 0.0f;
      gboolean dim;

      if (!nd || id < 0) continue;
      flags = emitted_node_flags (r, st, i);
      unpack_rgba (nd->rgba ? nd->rgba : 0x7FA8D8FFu, &cr, &cg, &cb, &ca);
      dim = (flags & CMACS_LIBREGNUM_NODE_DIM)
            && !(flags & CMACS_LIBREGNUM_NODE_MATCH);

      if (flags & CMACS_LIBREGNUM_NODE_MATCH)
        /* One accent colour for every hit, so the eye groups them. */
        { cr = 255; cg = 210; cb = 74; ca = 255; shine = 0.35f; }
      else if (dim)
        { cr /= 3; cg /= 3; cb /= 3; ca = 90; }
      else if (flags & CMACS_LIBREGNUM_NODE_NEIGHBOUR)
        /* One hop from the selection: brightened rather than recoloured,
           so it still reads as its own PARA bucket. */
        { cr = bump (cr); cg = bump (cg); cb = bump (cb); ca = 255;
          shine = 0.2f; }
      if (id == sel) shine = 0.6f;
      else if (id == hov) shine = MAX (shine, 0.45f);

      cmacs_libregnum_render_ctx_set_orb_color
        (r, orb, ((guint32) cr << 24) | ((guint32) cg << 16)
                 | ((guint32) cb << 8) | ca);
      cmacs_libregnum_render_ctx_set_orb_material
        (r, orb, shine, dim ? 0.0f : node_light (nd));
      cmacs_libregnum_render_ctx_set_billboard_color
        (r, glow, ((guint32) cr << 24) | ((guint32) cg << 16)
                  | ((guint32) cb << 8) | (dim ? 0u : id == sel ? 110u : 52u));
    }

  /* Edges follow their endpoints: an edge between two dimmed nodes is
     noise, one touching a match is context worth seeing, and one at the
     selection is the thing you landed there to look at. */
  for (i = 0; i < m; i++)
    {
      CmacsGraphEdge *e = cmacs_graph_edge (g, i);
      gint32 link = g_array_index (st->edge_link, gint32, i);
      CmacsGraphNode *ea, *eb;
      guint fa, fb;
      gint32 ia, ib;
      guint32 ca, cb;
      guint8 alpha = edge_rest_alpha (m);
      float width = ROAM_EDGE_WIDTH;

      if (!e || link < 0) continue;
      ea = cmacs_graph_node (g, e->a);
      eb = cmacs_graph_node (g, e->b);
      if (!ea || !eb) continue;
      fa = emitted_node_flags (r, st, e->a);
      fb = emitted_node_flags (r, st, e->b);
      ia = g_array_index (st->node_emit, gint32, e->a);
      ib = g_array_index (st->node_emit, gint32, e->b);

      if (any_match)
        {
          gboolean hit = ((fa | fb) & CMACS_LIBREGNUM_NODE_MATCH) != 0;
          alpha = hit ? 160 : 8;
          width = hit ? 1.6f : 1.0f;
        }
      else if (sel >= 0 && (ia == sel || ib == sel))
        { alpha = 225; width = 2.3f; }
      else if (hov >= 0 && (ia == hov || ib == hov))
        { alpha = 170; width = 1.7f; }
      else if (sel >= 0)
        alpha = (guint8) MAX (alpha / 2, 8);

      edge_colors (e, ea, eb, alpha, &ca, &cb);
      cmacs_libregnum_render_ctx_style_link (r, link, width, ca, cb, 0.0f);
    }
}

/* ── Camera ───────────────────────────────────────────────────────── */

void
cmacs_roamgraph_scene_set_projection (CmacsLibregnumRenderCtx *r,
                                      gboolean flat)
{
  LrgCamera3D *cam;
  SceneState *st = scene_state (r, TRUE);

  if (!r) return;
  st->flat = flat;

  cam = (LrgCamera3D *) cmacs_libregnum_render_ctx_get_camera (r);
  if (!cam) return;

  /* The flat view is a PERSPECTIVE camera locked head-on, not an
     orthographic one.

     Orthographic would be the obvious choice, but raylib overloads
     `fovy' to mean the view volume's world height when the projection
     is orthographic -- while graylib's grl_camera3d_set_fovy asserts
     `fovy < 180', a constraint that only makes sense for an angle.  A
     graph wider than 180 world units therefore cannot be framed: the
     assertion fires, g_return_if_fail bails, and the camera silently
     keeps a stale fovy -- once per frame, forever.

     Head-on perspective sidesteps that entirely, keeps fovy a real
     angle, and makes zoom (which dollies the camera) actually do
     something -- in orthographic, dollying changes nothing at all.  The
     foreshortening across a planar layout at this distance is not
     perceptible. */
  lrg_camera3d_set_projection (cam, LRG_PROJECTION_PERSPECTIVE);

  if (flat)
    {
      /* X right, Y up: the conventional 2D reading, matching the
         solver's DIMS == 2 layout, which snaps z to 0. */
      lrg_camera3d_set_up_xyz (cam, 0.0f, 1.0f, 0.0f);
      lrg_camera3d_set_fovy (cam, ROAM_FOV);
    }
  /* A flat view has nothing to orbit around; pan and zoom stay live. */
  cmacs_libregnum_render_ctx_set_orbit_locked (r, flat);
}

gboolean
cmacs_roamgraph_scene_flat_p (CmacsLibregnumRenderCtx *r)
{
  SceneState *st = scene_state (r, FALSE);
  return st ? st->flat : FALSE;
}

void
cmacs_roamgraph_scene_fit (CmacsLibregnumRenderCtx *r, CmacsGraph *g)
{
  SceneState *st = scene_state (r, TRUE);
  CmacsGraphFrame want = { 0 };
  double pos[3] = { 0.0, 0.0, 20.0 }, at[3] = { 0.0, 0.0, 0.0 };
  int vw = 0, vh = 0;

  if (!r || !g) return;
  cmacs_libregnum_render_ctx_get_size (r, &vw, &vh);
  want.flat = st->flat;
  /* A fixed three-quarter direction, so the first view of a cloud reads
     as three-dimensional rather than accidentally edge-on. */
  want.azimuth = 0.51;
  want.elevation = 0.41;
  want.fov = ROAM_FOV * G_PI / 180.0;
  want.aspect = (vw > 0 && vh > 0) ? (double) vw / (double) vh : 1.6;
  want.margin = 1.02;
  want.headroom = 0.02;
  want.trim = 0.02;
  (void) cmacs_graph_layout_frame (NULL, g, &want, pos, at);
  cmacs_libregnum_render_ctx_set_camera_state (r, pos[0], pos[1], pos[2],
                                               at[0], at[1], at[2],
                                               ROAM_FOV);
}

#endif /* HAVE_CMACS_ROAMGRAPH */
