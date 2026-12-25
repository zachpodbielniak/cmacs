/* cmacs-secondbrain-scene.c --- libregnum render half of the second brain.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Turns a CmacsGraph into libregnum drawables plus node-table entries
 * on a CmacsLibregnumRenderCtx.
 *
 * Translation-unit firewall: this file includes <libregnum.h> (and
 * therefore raylib.h), whose `Color' struct clashes with cmacs's
 * pgtkgui.h `Color' typedef, so it CANNOT include lisp.h/frame.h/
 * buffer.h.  It talks to cmacs only through the plain-C
 * cmacs-libregnum-render.h API, exactly like cmacs-roamgraph-scene.c.
 *
 * Where this differs from roamgraph, deliberately: roamgraph keeps ONE
 * visual vocabulary (a sphere per note) because every node there is the
 * same kind of thing.  Here they are not -- an application, a cron
 * routine, a note and a skill are different kinds of object, and the
 * shape is the primary signal.  The map should be readable before any
 * label resolves. */

#include <config.h>

#ifdef HAVE_CMACS_SECONDBRAIN

#include "cmacs-secondbrain-scene.h"
#include "cmacs-secondbrain-model.h"
#include "cmacs-graphcore-layout.h"

#include <libregnum.h>
#include <glib.h>
#include <math.h>
#include <string.h>

/* Separate node and edge budgets, never one shared cap.  A shared
 * budget spent edges-first can exhaust itself before a single node is
 * drawn -- the view then comes up with every link and no content, and
 * nothing errors.  See the same note in cmacs-roamgraph-scene.c. */
#define SB_MAX_NODE_DRAWABLES 12000
#define SB_MAX_EDGE_DRAWABLES 24000

/* A link at rest.  Drawn with ordinary blending, so a thousand of them on
 * one spot settle at their own colour instead of adding up to white --
 * but they still settle at SOLID, and a solid mat hides the nodes it is
 * there to relate.  So the more links there are the fainter each is:
 * SB_EDGE_ALPHA for the first SB_EDGE_FULL, then falling as a power a
 * little gentler than 1/m, to a floor that keeps the structure present.
 * One function, used by the build pass and the flag pass both, because
 * the two must agree or a recolour flattens every edge. */
#define SB_EDGE_ALPHA 140
#define SB_EDGE_FULL  60
#define SB_EDGE_FLOOR 16
#define SB_EDGE_WIDTH 1.3f

static guint8
edge_rest_alpha (guint m)
{
  double a = (double) SB_EDGE_ALPHA;
  if (m > SB_EDGE_FULL)
    a *= pow ((double) SB_EDGE_FULL / (double) m, 0.36);
  return (guint8) CLAMP (a, (double) SB_EDGE_FLOOR, (double) SB_EDGE_ALPHA);
}

/* Camera field of view, in degrees.  A real angle -- both projections
 * here are perspective (see set_projection). */
#define SB_FOV 40.0

/* Where the 3D view starts from, in radians.  High enough to look INTO
   the dish -- from lower down the near side hides the middle -- and low
   enough that it still is one. */
#define SB_VIEW_AZIMUTH   0.42
#define SB_VIEW_ELEVATION 0.66

/* Stations round a lane, and curved pieces in a band guide -- each of
 * which is a smooth arc in itself. */
#define SB_BAND_VERTICES 128
#define SB_GUIDE_ARCS    24

/* The dressing: luminous band LANES and a galactic CORE.
 *
 * The lanes are additive ribbons under each band -- a skirt rising to
 * the hub circle, a fill across the rows the members sit in, a skirt
 * falling away outside -- in the ring's own colour.  They turn four thin
 * guide hoops into four bands of light the nodes lie IN, which is what
 * makes the disc read as a galaxy's dust lanes rather than as dots on
 * wire.  Intensities are additive alpha, and low on purpose: a lane is
 * a place, not a light, and the nodes have to stay the brightest thing
 * on it.  Widths are fractions of the ring gap so they scale with the
 * layout. */
#define SB_LANE_IN      0.42   /* inner skirt width, ring gaps */
#define SB_LANE_OUT     0.70   /* outer skirt width, ring gaps */
#define SB_LANE_PEAK    54     /* additive alpha on the hub circle */
#define SB_LANE_MID     30     /* additive alpha at the members' outer row */
#define SB_LANE_STEPS   6      /* stations across a skirt */

/* The core is three additive glows and a fading disc on the origin:
   white-hot, then warm, then a cool corona, each wider than the last.
   The GLOWS are sized from the disc's OUTER edge -- a bulge is read
   against the galaxy it sits in, and sized from the innermost band
   (radius 6 on the real map, against a rim past 45) it came out as a
   pinprick under the centre label.  The DISC is sized from the
   innermost band, so the flat bright part stays inside the Skills ring
   and does not paint over it. */
#define SB_CORE_HOT_SIZE   0.10   /* x outer radius */
#define SB_CORE_WARM_SIZE  0.22
#define SB_CORE_COOL_SIZE  0.40   /* any wider and the corona paints the
                                     inner lanes blue */
#define SB_CORE_DISC       0.85   /* x innermost band radius */

/* ── Retained drawable references ──────────────────────────────────
 * Kept so a position or colour change is an in-place mutation rather
 * than another full rebuild.  Pointers are BORROWED: add_drawable takes
 * ownership and clear_drawables frees them, so these arrays must be
 * reset in lock-step with every clear. */

typedef struct
{
  GPtrArray *node_shapes;   /* LrgShape3D*, borrowed, emission order */

  /* Graph index -> emission index, or -1 when not emitted.  The shape
     arrays and the render context's node table are in EMISSION order
     while the graph is in GRAPH order, and the two diverge the moment
     anything is skipped -- which here is constant, because a collapsed
     department hides its whole subtree.  Reading node flags with a
     graph index would recolour the wrong nodes. */
  GArray    *node_emit;     /* gint32, one per graph node */
  GArray    *edge_link;     /* gint32, one per graph edge: its link in the
                               render context, or -1 */
  GArray    *edge_flip;     /* guint8, one per graph edge: drawn from b to
                               a, so that its lights run outward from the
                               selection */

  gboolean   flat;
  gboolean   concentric;   /* bands about the origin, not a force cloud */
  double     reach;        /* the disc's outer radius */
  double     bundle;       /* how far a long link bends to the centre */
  double     azimuth, elevation;   /* where the 3D view starts, radians */
  double     link_phase;   /* travelling-light phase, radians */
  GArray    *node_ring;    /* gint32 ring index, or -1, per node */
  GArray    *node_orb;     /* gint32 billboard index, or -1, per node */
  GArray    *node_glow;    /* gint32 glow billboard index, or -1 */
  gboolean   shading;      /* light the nodes */
  gboolean   glow;         /* halo billboard behind each node */
  gboolean   dressing;     /* band lanes + galactic core; see
                              scene_dress */
  gboolean   isolate;      /* dim everything outside the selection's
                              neighbourhood */
  gint       ring_filter;  /* CmacsSbRing to keep, or -1 for all */
  GHashTable *keep;        /* node id -> present: the tag/category
                              filter's keep set, or NULL for "everything".
                              A paint-time decision like the ring filter,
                              for the same reason: DIM belongs to search,
                              and a second writer of it is the two-owners
                              bug. */
} SceneState;

/* What each role is drawn as.  An application is a hexagonal plate and a
   skill a cut stone; everything else is a ball. */
static int
orb_shape_for (CmacsSbKind kind)
{
  switch (kind)
    {
    case CMACS_SB_KIND_SKILL: return CMACS_LIBREGNUM_ORB_GEM;
    case CMACS_SB_KIND_APP:   return CMACS_LIBREGNUM_ORB_PRISM;
    default:                  return -1;
    }
}

/* How many triangles a node is worth.
 *
 * Shading is per pixel, so this only decides how round the outline is.  A
 * hub is a landmark you fly to and look at; a leaf is a few pixels
 * across, and past SB_ORB_CROWD nodes no single leaf is being examined
 * at all. */
#define SB_ORB_CROWD 1200

static int
orb_lod_for (CmacsSbKind kind, guint n_visible)
{
  if (orb_shape_for (kind) >= 0)
    return orb_shape_for (kind);
  if (kind == CMACS_SB_KIND_HUB || kind == CMACS_SB_KIND_CENTRE)
    return CMACS_LIBREGNUM_ORB_LOD_HIGH;
  if (n_visible > SB_ORB_CROWD)
    return CMACS_LIBREGNUM_ORB_LOD_LOW;
  return CMACS_LIBREGNUM_ORB_LOD_MED;
}

/* Lights along a lit link: about one for every this many ring gaps of its
   length, so a long rope has more of them and they all travel at one
   speed. */
#define SB_BEAD_GAPS 0.75
#define SB_BEADS_MAX 9

/* Defined below, used by apply_flags which appears first. */
static gboolean node_in_selection (CmacsGraph *g, gint sel, guint i);
static void     scene_dress (CmacsLibregnumRenderCtx *r,
                             CmacsGraphLayout *layout, int dims,
                             double ring_gap);

static GHashTable *s_states;    /* CmacsLibregnumRenderCtx* -> SceneState* */

static void
scene_state_free (gpointer p)
{
  SceneState *st = p;

  if (!st) return;
  if (st->node_shapes) g_ptr_array_free (st->node_shapes, TRUE);
  if (st->node_ring) g_array_free (st->node_ring, TRUE);
  if (st->node_orb) g_array_free (st->node_orb, TRUE);
  if (st->node_glow) g_array_free (st->node_glow, TRUE);
  if (st->node_emit)   g_array_free (st->node_emit, TRUE);
  if (st->edge_link)   g_array_free (st->edge_link, TRUE);
  if (st->edge_flip)   g_array_free (st->edge_flip, TRUE);
  if (st->keep)        g_hash_table_unref (st->keep);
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
      /* No element free func: the entries are borrowed. */
      st->node_shapes = g_ptr_array_new ();
      st->node_ring = g_array_new (FALSE, FALSE, sizeof (gint32));
      st->node_orb = g_array_new (FALSE, FALSE, sizeof (gint32));
      st->node_glow = g_array_new (FALSE, FALSE, sizeof (gint32));
      st->shading = TRUE;
      st->glow = TRUE;
      st->ring_filter = -1;
      st->node_emit   = g_array_new (FALSE, FALSE, sizeof (gint32));
      st->edge_link   = g_array_new (FALSE, FALSE, sizeof (gint32));
      st->edge_flip   = g_array_new (FALSE, TRUE, sizeof (guint8));
      st->bundle      = 0.45;
      st->azimuth     = SB_VIEW_AZIMUTH;
      st->elevation   = SB_VIEW_ELEVATION;
      g_hash_table_insert (s_states, r, st);
    }
  return st;
}

/* Forget everything about R, flags included -- not merely empty the
   arrays.  The state table is keyed by the render context's ADDRESS, and
   a freed context's address is exactly what the allocator hands the next
   one; a state left behind here would then be inherited whole by a
   view that never set it.  That is not hypothetical: two tests in a row
   that attach, configure and detach saw the second one come up with the
   first one's dressing on, and every count it read was off by that. */
void
cmacs_secondbrain_scene_reset (CmacsLibregnumRenderCtx *r)
{
  if (!r || !s_states) return;
  g_hash_table_remove (s_states, r);
}

/* ── Colour ───────────────────────────────────────────────────────── */

static void
unpack_rgba (guint32 rgba, guint8 *cr, guint8 *cg, guint8 *cb, guint8 *ca)
{
  *cr = (guint8) ((rgba >> 24) & 0xFF);
  *cg = (guint8) ((rgba >> 16) & 0xFF);
  *cb = (guint8) ((rgba >> 8) & 0xFF);
  *ca = (guint8) (rgba & 0xFF);
  /* Alpha 0 means "opaque", not "invisible": a caller that packs a
     colour without thinking about alpha wants to see the node. */
  if (*ca == 0) *ca = 0xFF;
}

/* An endpoint's own colour, muted and lifted slightly.  The
   lift keeps a link between two dark nodes visible; keeping most of the
   hue is what makes a bundle of links read as belonging to the
   departments it joins rather than as generic white noise laid over
   them.  Same single-source-of-truth rule as roamgraph: the build pass
   and the flag pass must agree or recolouring flattens every edge. */
static guint32
edge_tint (guint32 rgba, guint8 alpha)
{
  guint8 cr, cg, cb, ca;

  unpack_rgba (rgba ? rgba : 0x7FA8D8FFu, &cr, &cg, &cb, &ca);
  cr = (guint8) (((int) cr * 5 + 170) / 6);
  cg = (guint8) (((int) cg * 5 + 180) / 6);
  cb = (guint8) (((int) cb * 5 + 215) / 6);
  return ((guint32) cr << 24) | ((guint32) cg << 16) | ((guint32) cb << 8)
         | alpha;
}

/* The colours of edge E at its ends: each end in its own node's colour,
   so a link between departments runs from one to the other. */
static void
edge_colors (CmacsGraphEdge *e, CmacsGraphNode *a, CmacsGraphNode *b,
             guint8 alpha, guint32 *ca, guint32 *cb)
{
  /* Similarity edges keep their own violet so they are never mistaken
     for a connection the user actually made. */
  if (e->kind == CMACS_GRAPH_EDGE_SIM)
    {
      *ca = *cb = 0x966ED200u | alpha;
      return;
    }
  *ca = edge_tint (a->rgba, alpha);
  *cb = edge_tint (b->rgba, alpha);
}

/* Where the curve from A to B bends toward.
 *
 * In a map of bands it is the centre, by way of the two departments: all
 * the links from one to another share the point between their hubs, so
 * they gather on the way and part again near their ends, and a thousand
 * of them are a few streams rather than a hatching.  The pull grows with
 * the length, and a link to a neighbour stays all but straight.  In a cloud
 * there is no centre to speak of, and a slight bow -- always to the same
 * side, seen from the first end -- keeps two links apart that would
 * otherwise lie on one line. */
static void
link_control (SceneState *st, CmacsGraph *g, CmacsGraphNode *a,
              CmacsGraphNode *b, float c[3])
{
  double dx = (double) b->x - (double) a->x;
  double dy = (double) b->y - (double) a->y;
  double dz = (double) b->z - (double) a->z;
  double len = sqrt (dx * dx + dy * dy + dz * dz);

  c[0] = 0.5f * (a->x + b->x);
  c[1] = 0.5f * (a->y + b->y);
  c[2] = 0.5f * (a->z + b->z);
  if (len < 1e-6 || st->bundle <= 0.0) return;

  if (st->concentric)
    {
      double pull = st->bundle * MIN (1.0, len / MAX (st->reach, 1.0));
      CmacsGraphNode *ha = (a->parent >= 0 && a->parent != b->parent)
                             ? cmacs_graph_node (g, (guint) a->parent) : NULL;
      CmacsGraphNode *hb = (b->parent >= 0 && a->parent != b->parent)
                             ? cmacs_graph_node (g, (guint) b->parent) : NULL;

      if (ha && hb && ha->visible && hb->visible)
        {
          float k = (float) MIN (1.0, 2.0 * st->bundle);
          c[0] += k * (0.5f * (ha->x + hb->x) - c[0]);
          c[1] += k * (0.5f * (ha->y + hb->y) - c[1]);
          c[2] += k * (0.5f * (ha->z + hb->z) - c[2]);
        }
      c[0] *= (float) (1.0 - pull);
      c[2] *= (float) (1.0 - pull);
      /* In 3D the height is not part of the distance to the axis: the
         link stays above the dish it crosses. */
      if (st->flat) c[1] *= (float) (1.0 - pull);
    }
  else if (st->flat)
    {
      c[0] += (float) (-dy * 0.16 * st->bundle);
      c[1] += (float) ( dx * 0.16 * st->bundle);
    }
  else
    c[1] += (float) (len * 0.16 * st->bundle);
}

/* Put edge I's link where its nodes are. */
static void
place_link (CmacsLibregnumRenderCtx *r, SceneState *st, CmacsGraph *g,
            guint i)
{
  CmacsGraphEdge *e = cmacs_graph_edge (g, i);
  gint32 link = g_array_index (st->edge_link, gint32, i);
  CmacsGraphNode *a, *b;
  float pa[3], pb[3], pc[3];

  if (!e || link < 0) return;
  a = cmacs_graph_node (g, e->a);
  b = cmacs_graph_node (g, e->b);
  if (!a || !b) return;
  if (g_array_index (st->edge_flip, guint8, i))
    { CmacsGraphNode *t = a; a = b; b = t; }
  pa[0] = a->x; pa[1] = a->y; pa[2] = a->z;
  pb[0] = b->x; pb[1] = b->y; pb[2] = b->z;
  link_control (st, g, a, b, pc);
  cmacs_libregnum_render_ctx_move_link (r, link, pa, pb, pc);
}

/* ── Glyphs ───────────────────────────────────────────────────────── */

/* Plain geometry for a node, for when the lit pass is off or refused it.
 *
 * A 6-slice cylinder is a hex prism -- libregnum has no hex primitive,
 * and this is the same thing with no new geometry code.  A skill is a
 * low-subdivision icosphere, which reads as a faceted gem against the
 * smooth spheres of memory.  (The reference design draws skills as
 * four-pointed stars; that needs a custom mesh and is deliberately not
 * done here.) */
static LrgShape3D *
glyph_for (CmacsSbKind kind, CmacsGraphNode *nd, GrlColor *col)
{
  float x = nd->x, y = nd->y, z = nd->z;
  float rad = nd->radius;

  switch (kind)
    {
    case CMACS_SB_KIND_APP:
      return LRG_SHAPE3D (lrg_cylinder3d_new_full (x, y, z, rad,
                                                   rad * 0.45f, 6, col));
    case CMACS_SB_KIND_SKILL:
      /* 1 subdivision, the coarsest the property allows (its range is
         1..6).  Passing 0 is a GObject CRITICAL per node -- and the
         shape still constructs, so it is a warning storm rather than a
         failure.  Coarse is what is wanted here: the facets are the
         point, so a skill reads as a gem beside memory's smooth
         spheres. */
      return LRG_SHAPE3D (lrg_icosphere3d_new_full (x, y, z, rad, 1, col));
    case CMACS_SB_KIND_ROUTINE:
    case CMACS_SB_KIND_HUB:
    case CMACS_SB_KIND_CENTRE:
    case CMACS_SB_KIND_FOLDER:
    case CMACS_SB_KIND_FILE:
    default:
      {
        LrgSphere3D *s = lrg_sphere3d_new_at (x, y, z, rad);
        lrg_shape_set_color (LRG_SHAPE (s), col);
        /* Spend triangles where they show: a hub is large enough that
           facets are obvious, a leaf is a few pixels across. */
        if (kind == CMACS_SB_KIND_HUB || kind == CMACS_SB_KIND_CENTRE)
          { lrg_sphere3d_set_rings (s, 12); lrg_sphere3d_set_slices (s, 18); }
        else
          { lrg_sphere3d_set_rings (s, 6);  lrg_sphere3d_set_slices (s, 10); }
        return LRG_SHAPE3D (s);
      }
    }
}

static CmacsSbKind
kind_of (CmacsGraphNode *nd)
{
  /* The Lisp side packs the role into the node's `level' field, which
     is otherwise unused here -- graphcore carries it for roamgraph's
     heading depth.  Reusing it avoids widening the shared struct for
     one consumer's enum. */
  int k = nd->level;
  if (k < 0 || k >= CMACS_SB_KIND_COUNT) return CMACS_SB_KIND_FILE;
  return (CmacsSbKind) k;
}

/* ── Dressing ─────────────────────────────────────────────────────── */

/* One station of a ring at radius RAD and azimuth A, in the layout's
   own frame: XY in 2D, the ground plane with the warp on Y in 3D. */
static void
ring_point (CmacsGraphLayout *layout, int dims, double rad, double a,
            float *out)
{
  double h = (dims == 2 || rad <= 0.0)
               ? 0.0 : cmacs_graph_layout_warp_height (layout, rad, a);

  if (dims == 2)
    { out[0] = (float) (rad * cos (a)); out[1] = (float) (rad * sin (a));
      out[2] = 0.0f; }
  else
    { out[0] = (float) (rad * cos (a)); out[1] = (float) h;
      out[2] = (float) (rad * sin (a)); }
}

/* A closed annulus between radii R_IN and R_OUT, alpha A_IN on the inner
   rail and A_OUT on the outer, following the warp.  Either radius may
   be zero, which collapses that rail onto the origin and makes the
   ribbon a disc. */
static void
dress_annulus (CmacsLibregnumRenderCtx *r, CmacsGraphLayout *layout,
               int dims, double r_in, double r_out,
               guint8 cr, guint8 cg, guint8 cb, guint8 a_in, guint8 a_out)
{
  float   in_xyz[SB_BAND_VERTICES * 3], out_xyz[SB_BAND_VERTICES * 3];
  guint32 in_c[SB_BAND_VERTICES], out_c[SB_BAND_VERTICES];
  guint32 base = ((guint32) cr << 24) | ((guint32) cg << 16)
                 | ((guint32) cb << 8);
  int v;

  for (v = 0; v < SB_BAND_VERTICES; v++)
    {
      double a = 2.0 * G_PI * (double) v / SB_BAND_VERTICES;
      ring_point (layout, dims, r_in,  a, &in_xyz[v * 3]);
      ring_point (layout, dims, r_out, a, &out_xyz[v * 3]);
      in_c[v]  = base | a_in;
      out_c[v] = base | a_out;
    }
  cmacs_libregnum_render_ctx_add_ribbon (r, in_xyz, out_xyz, in_c, out_c,
                                         SB_BAND_VERTICES, TRUE);
}

static void
scene_dress (CmacsLibregnumRenderCtx *r, CmacsGraphLayout *layout,
             int dims, double ring_gap)
{
  double r0 = 0.0, rout = 0.0;
  int band;

  if (ring_gap <= 0.0) ring_gap = 6.0;

  /* Lanes: one per band, at the radius the layout placed it -- the same
     rule the guides follow, for the same reason (see the guides). */
  for (band = 0; band < CMACS_SB_RING_COUNT; band++)
    {
      double rad = cmacs_graph_layout_band_radius (layout, (guint) band);
      double dep = cmacs_graph_layout_band_depth (layout, (guint) band);
      guint8 cr, cg, cb, ca;
      int k;

      if (rad <= 0.0)
        {
          rad = cmacs_sb_ring_radius ((CmacsSbRing) band, ring_gap);
          dep = ring_gap * 0.35;
        }
      if (dep <= 0.0) dep = ring_gap * 0.35;
      if (band == 0 || r0 <= 0.0) r0 = rad;
      rout = MAX (rout, rad + dep);

      unpack_rgba (cmacs_sb_ring_color ((CmacsSbRing) band),
                   &cr, &cg, &cb, &ca);
      /* Skirt in, fill across the members, skirt out.  The peak is on
         the hub circle, where the guide line runs.  The skirts ease in
         and out over several stations: a straight ramp has a visible
         crease at each end. */
      for (k = 0; k < SB_LANE_STEPS; k++)
        {
          double t0 = (double) k / SB_LANE_STEPS;
          double t1 = (double) (k + 1) / SB_LANE_STEPS;
          double e0 = t0 * t0 * (3.0 - 2.0 * t0);
          double e1 = t1 * t1 * (3.0 - 2.0 * t1);
          double in = SB_LANE_IN * ring_gap, out = SB_LANE_OUT * ring_gap;

          dress_annulus (r, layout, dims,
                         MAX (0.0, rad - in * (1.0 - t0)),
                         MAX (0.0, rad - in * (1.0 - t1)), cr, cg, cb,
                         (guint8) (SB_LANE_PEAK * e0),
                         (guint8) (SB_LANE_PEAK * e1));
          dress_annulus (r, layout, dims,
                         rad + dep + out * t0, rad + dep + out * t1,
                         cr, cg, cb,
                         (guint8) (SB_LANE_MID * (1.0 - e0)),
                         (guint8) (SB_LANE_MID * (1.0 - e1)));
        }
      dress_annulus (r, layout, dims, rad, rad + dep,
                     cr, cg, cb, SB_LANE_PEAK, SB_LANE_MID);
    }

  /* The core.  A disc fading out toward the innermost band, and three
     glows stacked on the origin.  Warm at the centre and cool at the
     edge, which is the palette every picture of a galactic bulge has
     taught the eye to expect.  The centre node sits inside all of it
     and comes out white-hot, which is the right thing to happen to the
     one node everything else hangs off. */
  if (r0 <= 0.0) r0 = ring_gap;
  if (rout <= 0.0) rout = ring_gap * 4.0;
  dress_annulus (r, layout, dims, 0.0, r0 * SB_CORE_DISC,
                 255, 236, 200, 58, 0);
  cmacs_libregnum_render_ctx_add_billboard_glow
    (r, 0.0f, 0.0f, 0.0f, (float) (rout * SB_CORE_HOT_SIZE),  0xFFF4D690u);
  cmacs_libregnum_render_ctx_add_billboard_glow
    (r, 0.0f, 0.0f, 0.0f, (float) (rout * SB_CORE_WARM_SIZE), 0xFFB86E48u);
  cmacs_libregnum_render_ctx_add_billboard_glow
    (r, 0.0f, 0.0f, 0.0f, (float) (rout * SB_CORE_COOL_SIZE), 0x6E8CFF16u);
}

/* A department's ring and the disc inside it, at rest. */
#define SB_HUB_RING 150u
#define SB_HUB_FILL 34u

/* Glow at rest, as additive alpha.  Light is for what stands out: with
   every note shining the notes are a haze. */
#define SB_GLOW_HUB  58
#define SB_GLOW_LEAF 10

/* The direction the disc faces where ND stands, so that a ring round it
   lies on the disc. */
static void
ring_normal (CmacsGraphLayout *layout, int dims, CmacsGraphNode *nd,
             float out[3])
{
  double u = (double) nd->tx, v = (double) nd->tz;
  double rad = sqrt (u * u + v * v), a, d, slope, len;

  out[0] = 0.0f; out[1] = 0.0f; out[2] = 1.0f;
  if (dims == 2) return;
  out[1] = 1.0f; out[2] = 0.0f;
  if (rad < 1e-3 || !layout) return;
  a = atan2 (v, u);
  d = rad * 0.02;
  slope = (cmacs_graph_layout_warp_height (layout, rad + d, a)
           - cmacs_graph_layout_warp_height (layout, rad - d, a)) / (2.0 * d);
  len = sqrt (1.0 + slope * slope);
  out[0] = (float) (-slope * u / rad / len);
  out[1] = (float) (1.0 / len);
  out[2] = (float) (-slope * v / rad / len);
}

/* ── Build ────────────────────────────────────────────────────────── */

guint
cmacs_secondbrain_scene_build (CmacsLibregnumRenderCtx *r, CmacsGraph *g,
                               CmacsGraphLayout *layout,
                               int dims, double ring_gap,
                               gboolean band_guides)
{
  SceneState *st;
  guint n, m, i, emitted = 0;
  guint n_nodes_drawn = 0, n_edges_drawn = 0;

  if (!r || !g) return 0;
  st = scene_state (r, TRUE);

  /* clear_drawables also clears the node table, so both of our
     borrowed-pointer arrays must be dropped at the same moment.
     Billboards go with them now that nodes own some: they are not
     cleared by clear_drawables, so without this every refresh would
     append another impostor per node -- thousands of them, stacking up
     at the positions the nodes used to be in.  Icons are re-applied
     after the build, which is why clearing here is safe. */
  cmacs_libregnum_render_ctx_clear_drawables (r);
  cmacs_libregnum_render_ctx_clear_billboards (r);
  cmacs_libregnum_render_ctx_clear_orbs (r);
  cmacs_libregnum_render_ctx_clear_ribbons (r);
  cmacs_libregnum_render_ctx_clear_links (r);
  cmacs_libregnum_render_ctx_clear_rings (r);
  g_ptr_array_set_size (st->node_shapes, 0);
  g_array_set_size (st->node_ring, 0);
  g_array_set_size (st->node_orb, 0);
  g_array_set_size (st->node_glow, 0);

  n = cmacs_graph_n_nodes (g);
  m = cmacs_graph_n_edges (g);

  g_array_set_size (st->node_emit, n);
  g_array_set_size (st->edge_link, m);
  g_array_set_size (st->edge_flip, 0);
  g_array_set_size (st->edge_flip, m);
  {
    guint z;
    for (z = 0; z < n; z++) g_array_index (st->node_emit, gint32, z) = -1;
    for (z = 0; z < m; z++) g_array_index (st->edge_link, gint32, z) = -1;
  }

  st->flat = (dims == 2);
  st->concentric = (layout != NULL
                    && cmacs_graph_layout_get_kind (layout)
                         != CMACS_GRAPH_LAYOUT_FORCE);
  st->reach = ring_gap * 4.0;
  for (i = 0; i < CMACS_SB_RING_COUNT; i++)
    st->reach = MAX (st->reach,
                     cmacs_graph_layout_band_radius (layout, i)
                     + cmacs_graph_layout_band_depth (layout, i));

  /* The dressing goes under everything: lanes and core are additive
     ribbons and glows that write no depth, so whatever is drawn after
     them sits on them. */
  if (st->dressing)
    scene_dress (r, layout, dims, ring_gap);

  /* Band guides first, so everything else draws over them.  They are
     static scenery: a translucent circle per ARMS ring, which is what
     turns four arcs of dots into four named layers.  They carry no node
     table entry -- they are not pickable, and a stray click on the
     ring you were aiming past is worse than no target at all. */
  if (band_guides)
    {
      int band;
      for (band = 0; band < CMACS_SB_RING_COUNT; band++)
        {
          /* Where the band ACTUALLY is, not where its index suggests.
             A band's radius grows with its population -- a department of
             a thousand notes needs the circumference to spread over --
             so the fixed per-index formula this used to call was simply
             a different number: it drew guides at 6/12/18/24 while the
             bands sat at 6/29/41/45, four small hoops adrift in the
             middle of a map five times their size.  The formula is kept
             only for a band the layout never placed, so the ARMS frame
             still shows all four rings when one is empty. */
          double rad = cmacs_graph_layout_band_radius (layout, (guint) band);
          guint32 rgba = cmacs_sb_ring_color ((CmacsSbRing) band);
          guint8 cr, cg, cb, ca;
          int v;

          if (rad <= 0.0)
            rad = cmacs_sb_ring_radius ((CmacsSbRing) band, ring_gap);
          unpack_rgba (rgba, &cr, &cg, &cb, &ca);

          /* A run of curved pieces rather than a circle, because a
             circle is flat and the band it names is not: the galaxy warp
             lifts one side of the disc and drops the other, and a flat
             ring cuts straight through that instead of following it.
             Sampling the layout's own warp is also what keeps the two in
             step when the tilt changes. */
          for (v = 0; v < SB_GUIDE_ARCS; v++)
            {
              double a0 = 2.0 * G_PI * (double) v / SB_GUIDE_ARCS;
              double a1 = 2.0 * G_PI * (double) (v + 1) / SB_GUIDE_ARCS;
              guint32 col = ((guint32) cr << 24) | ((guint32) cg << 16)
                            | ((guint32) cb << 8)
                            | (guint32) (st->dressing ? 120 : 90);
              float pa[3], pb[3], pc[3];
              int k;

              ring_point (layout, dims, rad, a0, pa);
              ring_point (layout, dims, rad, a1, pb);
              /* The control point that sends the curve through the ring
                 halfway along. */
              ring_point (layout, dims, rad, 0.5 * (a0 + a1), pc);
              for (k = 0; k < 3; k++)
                pc[k] = 2.0f * pc[k] - 0.5f * (pa[k] + pb[k]);
              cmacs_libregnum_render_ctx_add_link (r, pa, pb, pc, 1.3f,
                                                   col, col, TRUE);
            }
        }
    }

  /* Links.  The renderer draws them after the solid geometry with the
     depth test on, so they pass behind the nodes in front of them
     whatever order things are emitted in here. */
  for (i = 0; i < m; i++)
    {
      CmacsGraphEdge *e = cmacs_graph_edge (g, i);
      CmacsGraphNode *a, *b;
      float at[3] = { 0.0f, 0.0f, 0.0f };
      guint32 ca, cb;
      gint link;

      if (!e) continue;
      a = cmacs_graph_node (g, e->a);
      b = cmacs_graph_node (g, e->b);
      if (!a || !b) continue;
      /* An edge into a collapsed subtree has no visible endpoint to
         join, so it would be a line to nowhere. */
      if (!a->visible || !b->visible) continue;
      if (n_edges_drawn >= SB_MAX_EDGE_DRAWABLES) break;

      edge_colors (e, a, b, edge_rest_alpha (m), &ca, &cb);
      link = cmacs_libregnum_render_ctx_add_link (r, at, at, NULL,
                                                  SB_EDGE_WIDTH, ca, cb,
                                                  FALSE);
      if (link < 0) break;
      g_array_index (st->edge_link, gint32, i) = link;
      place_link (r, st, g, i);
      n_edges_drawn++;
    }

  /* Nodes.  One glyph and one node-table entry each; the node-table
     `path' is the caller's id string, because the numeric scene id is
     insertion order and is stale the moment the scene is rebuilt. */
  for (i = 0; i < n; i++)
    {
      CmacsGraphNode *nd = cmacs_graph_node (g, i);
      CmacsSbKind kind;
      LrgShape3D *shape;
      g_autoptr (GrlColor) col = NULL;
      guint8 cr, cg, cb, ca;
      double ring_radius = 0.0;
      guint id;

      if (!nd || !nd->visible) continue;
      if (n_nodes_drawn >= SB_MAX_NODE_DRAWABLES) break;

      kind = kind_of (nd);
      unpack_rgba (nd->rgba ? nd->rgba
                            : cmacs_sb_ring_color ((CmacsSbRing) nd->ring),
                   &cr, &cg, &cb, &ca);
      col = grl_color_new (cr, cg, cb, ca);

      g_array_index (st->node_emit, gint32, i) = (gint32) n_nodes_drawn;

      /* A lit node is drawn ONLY by the orb pass, with no shape under it:
         the unlit one is a flat patch of colour and would show through
         the lit one wherever the two tessellations disagree.
         node_shapes still gets an entry -- NULL -- so it stays
         index-aligned with the other per-node arrays. */
      if (st->shading)
        shape = NULL;
      else
        {
          shape = glyph_for (kind, nd, col);
          lrg_shape_set_color (LRG_SHAPE (shape), col);
          cmacs_libregnum_render_ctx_add_drawable (r, shape);
        }
      g_ptr_array_add (st->node_shapes, shape);

      /* Lighting: every glyph is an instance in the renderer's lit pass.
         The array gets an entry either way, so it stays index-aligned
         with node_shapes. */
      {
        gint32 orb = -1;

        if (shape == NULL)
          {
            orb = cmacs_libregnum_render_ctx_add_orb
                    (r, nd->x, nd->y, nd->z, nd->radius,
                     ((guint32) cr << 24) | ((guint32) cg << 16)
                     | ((guint32) cb << 8) | (guint32) ca,
                     orb_lod_for (kind, n));
            if (orb < 0)
              {
                /* The orb pass refused it: fall back to plain geometry
                   rather than leaving an invisible node.  A node that
                   silently stops being drawn is far worse than one that
                   is drawn flat. */
                shape = glyph_for (kind, nd, col);
                lrg_shape_set_color (LRG_SHAPE (shape), col);
                cmacs_libregnum_render_ctx_add_drawable (r, shape);
                g_ptr_array_index (st->node_shapes,
                                   st->node_shapes->len - 1) = shape;
              }
          }
        g_array_append_val (st->node_orb, orb);

        if (kind == CMACS_SB_KIND_HUB || kind == CMACS_SB_KIND_CENTRE)
          cmacs_libregnum_render_ctx_set_orb_material (r, orb, 0.0f, 1.0f);
      }

      /* A ring round a department, wider the more it holds: the size of
         the ball says "large" and "small", and a thing that is a
         container should not look like a large note.  A routine has a
         tight one, being a thing that goes round. */
      {
        gint32 ring = -1;
        double rr = 0.0;

        if (kind == CMACS_SB_KIND_HUB)
          rr = (double) nd->radius
                 * (1.38 + 0.13 * log (1.0 + (double) nd->descendants));
        else if (kind == CMACS_SB_KIND_ROUTINE)
          rr = (double) nd->radius * 1.55;
        if (rr > 0.0)
          {
            float nrm[3];
            guint32 base = ((guint32) cr << 24) | ((guint32) cg << 16)
                           | ((guint32) cb << 8);
            ring_normal (layout, dims, nd, nrm);
            ring = cmacs_libregnum_render_ctx_add_ring
                     (r, nd->x, nd->y, nd->z, (float) rr, nrm,
                      kind == CMACS_SB_KIND_HUB ? 1.7f : 1.1f,
                      base | SB_HUB_RING, base | SB_HUB_FILL);
          }
        g_array_append_val (st->node_ring, ring);
        ring_radius = rr;
      }

      /* The glow: a soft additive halo in the node's own colour, drawn
         by the renderer's glow layer.  This is what seats the map in
         its background -- against the nebula a flat-lit glyph reads as
         a sticker, a glowing one as a light source.  The halo uses the
         RAW node colour, not the lifted impostor tint: additive
         blending can only brighten, so there is no specular to buy
         headroom for, and the halo's job is to say the category as
         loudly as the node does.  Landmarks glow wider and brighter --
         they are the wayfinding.  Alpha scales the additive intensity;
         these rest values leave room above for the flag states. */
      {
        gint32 glow = -1;

        if (st->glow)
          {
            gboolean landmark = (kind == CMACS_SB_KIND_HUB
                                 || kind == CMACS_SB_KIND_CENTRE);
            float gsize = nd->radius * (landmark ? 5.4f : 3.4f);
            guint32 grgba = ((guint32) cr << 24) | ((guint32) cg << 16)
                            | ((guint32) cb << 8)
                            | (guint32) (landmark ? SB_GLOW_HUB : SB_GLOW_LEAF);
            glow = cmacs_libregnum_render_ctx_add_billboard_glow
                     (r, nd->x, nd->y, nd->z, gsize, grgba);
          }
        g_array_append_val (st->node_glow, glow);
      }

      n_nodes_drawn++;

      id = cmacs_libregnum_render_ctx_add_node (r, nd->id, nd->title,
                                                FALSE, 0, -1,
                                                nd->x, nd->y, nd->z,
                                                nd->radius, nd->radius,
                                                nd->radius);
      if (ring_radius > 0.0)
        cmacs_libregnum_render_ctx_set_node_clearance (r, (gint) id,
                                                       (float) ring_radius);
      /* Hubs and the centre are permanent landmarks, so the ring names
         and department names are readable without pointing at
         anything; leaves label on hover or the map is unreadable. */
      cmacs_libregnum_render_ctx_set_node_label_mode
        (r, (gint) id,
         (kind == CMACS_SB_KIND_HUB || kind == CMACS_SB_KIND_CENTRE)
           ? CMACS_LIBREGNUM_LABEL_ALWAYS
           : CMACS_LIBREGNUM_LABEL_HOVER);
      emitted++;
    }

  return emitted;
}

/* ── Icons ────────────────────────────────────────────────────────
 *
 * libregnum ships LrgVectorImage -- an SVG rasteriser that renders to a
 * GrlTexture at any target size -- and until now nothing in cmacs used
 * it.  Pairing it with the render context's billboard list gives real
 * application icons with no new render plumbing: the billboard path
 * already draws camera-facing textured quads every frame.
 *
 * Rasterised at a fixed pixel size and uploaded once.  Re-rendering per
 * frame would be the obvious mistake: an SVG rasterise is orders of
 * magnitude more expensive than the draw it feeds. */

gboolean
cmacs_secondbrain_scene_add_icon (CmacsLibregnumRenderCtx *r,
                                  const char *svg_path,
                                  float x, float y, float z,
                                  float size, int px)
{
  g_autoptr (GError) error = NULL;
  g_autoptr (LrgVectorImage) img = NULL;
  GrlTexture *tex;

  if (!r || !svg_path || !*svg_path) return FALSE;
  if (px <= 0) px = 128;

  img = lrg_vector_image_new_from_file (svg_path, &error);
  if (!img) return FALSE;

  /* Transparent background, aspect preserved: an icon squashed to fill
     a square reads as a different icon. */
  tex = lrg_vector_image_render_to_texture (img, px, px, NULL, TRUE);
  if (!tex) return FALSE;

  /* add_billboard takes ownership of the texture. */
  cmacs_libregnum_render_ctx_add_billboard (r, x, y, z, tex, size);
  return TRUE;
}

/* ── Position sync ────────────────────────────────────────────────── */

void
cmacs_secondbrain_scene_sync_positions (CmacsLibregnumRenderCtx *r,
                                        CmacsGraph *g)
{
  SceneState *st = scene_state (r, FALSE);
  guint n, m, i, node_i = 0;

  if (!st || !g) return;

  n = cmacs_graph_n_nodes (g);
  m = cmacs_graph_n_edges (g);

  if (m == st->edge_link->len)
    for (i = 0; i < m; i++)
      place_link (r, st, g, i);

  for (i = 0; i < n && node_i < st->node_shapes->len; i++)
    {
      CmacsGraphNode *nd = cmacs_graph_node (g, i);
      LrgShape3D *shape;

      if (!nd || !nd->visible) continue;
      shape = g_ptr_array_index (st->node_shapes, node_i);
      if (shape)
        lrg_shape3d_set_position_xyz (shape, nd->x, nd->y, nd->z);

      /* The orb travels with its node.  It IS the node for every
         sphere-shaped glyph, so leaving it behind does not misplace a
         highlight -- it misplaces the node. */
      if (st->node_orb && node_i < st->node_orb->len)
        {
          gint32 orb = g_array_index (st->node_orb, gint32, node_i);
          if (orb >= 0)
            cmacs_libregnum_render_ctx_move_orb (r, orb,
                                                 nd->x, nd->y, nd->z);
        }

      /* And the glow: a halo left behind is a ghost light where the
         node used to be. */
      if (st->node_glow && node_i < st->node_glow->len)
        {
          gint32 glow = g_array_index (st->node_glow, gint32, node_i);
          if (glow >= 0)
            cmacs_libregnum_render_ctx_move_billboard (r, glow,
                                                       nd->x, nd->y, nd->z);
        }

      if (st->node_ring && node_i < st->node_ring->len)
        cmacs_libregnum_render_ctx_move_ring
          (r, g_array_index (st->node_ring, gint32, node_i),
           nd->x, nd->y, nd->z);

      /* Keep the pick box under the glyph, or clicking lands on
         wherever the node used to be -- which during a tween is every
         frame. */
      cmacs_libregnum_render_ctx_move_node (r, (gint) node_i,
                                            nd->x, nd->y, nd->z);
      node_i++;
    }
}

/* ── Highlighting ─────────────────────────────────────────────────── */

static guint8
bump (guint8 c)
{
  int v = (int) c + (255 - (int) c) * 3 / 10;
  return (guint8) MIN (255, v);
}

static guint
emitted_node_flags (CmacsLibregnumRenderCtx *r, SceneState *st, guint i)
{
  gint32 e;

  if (!st->node_emit || i >= st->node_emit->len) return 0;
  e = g_array_index (st->node_emit, gint32, i);
  if (e < 0) return 0;
  return cmacs_libregnum_render_ctx_get_node_flags (r, e);
}

/* Is graph node I excluded by the ring filter or by isolate mode?
 *
 * These are COLOUR decisions, not flag writes, on purpose.  The DIM
 * flag belongs to the search machinery (set_match_set), and a second
 * writer would have to agree with it about when to clear -- the classic
 * two-owners bug.  Deciding at paint time costs one comparison per node
 * per repaint and owns nothing.
 *
 * The centre is exempt from the ring filter: it belongs to every ring,
 * and a map filtered to Routines with its own centre dimmed looks
 * broken rather than filtered. */
static gboolean
node_filtered_out (SceneState *st, CmacsGraph *g, const guint8 *near,
                   guint i)
{
  CmacsGraphNode *nd = cmacs_graph_node (g, i);

  if (!nd) return FALSE;
  if (st->ring_filter >= 0
      && kind_of (nd) != CMACS_SB_KIND_CENTRE
      && (gint) nd->ring != st->ring_filter)
    return TRUE;
  /* The keep set: whatever the Lisp side's tag/category filter decided
     survives.  The centre is exempt for the same reason as above; a hub
     is the Lisp side's call -- it puts a department's hub in the set
     when any member is kept, so a filtered map still shows which wedges
     the survivors live in. */
  if (st->keep
      && kind_of (nd) != CMACS_SB_KIND_CENTRE
      && !(nd->id && g_hash_table_contains (st->keep, nd->id)))
    return TRUE;
  if (st->isolate && near && near[i] == 0)
    return TRUE;
  return FALSE;
}

/* How many neighbours of a selection are lit and named.  A note has a few
   and gets them all, up to SB_NEIGHBOURS; a department has hundreds,
   whose names would cover the other departments, and gets the best
   connected SB_NEIGHBOURS_OF_MANY. */
#define SB_NEIGHBOURS         20
#define SB_NEIGHBOURS_OF_MANY 8

static int
degree_cmp (const void *pa, const void *pb)
{
  guint a = *(const guint *) pa, b = *(const guint *) pb;
  return (a < b) - (a > b);
}

/* The fewest links a neighbour (NEAR 1) must have to be lit and named; 0
   when they all are. */
static guint
neighbour_threshold (CmacsGraph *g, const guint8 *near)
{
  const guint most = SB_NEIGHBOURS_OF_MANY;
  guint n = cmacs_graph_n_nodes (g), i, k = 0, least = 0;
  guint *deg = g_new (guint, MAX (n, 1u));

  for (i = 0; i < n; i++)
    if (near[i] == 1) deg[k++] = cmacs_graph_node (g, i)->edge_count;
  if (k > SB_NEIGHBOURS)
    {
      qsort (deg, k, sizeof *deg, degree_cmp);
      least = deg[most - 1];
      /* Many share that number: rather too few than all of them. */
      if (deg[MIN (k - 1, 2 * most)] == least && deg[0] > least) least++;
    }
  g_free (deg);
  return least;
}

void
cmacs_secondbrain_scene_apply_flags (CmacsLibregnumRenderCtx *r,
                                     CmacsGraph *g)
{
  SceneState *st = scene_state (r, FALSE);
  guint n, m, i, node_i = 0;
  gboolean any_match = FALSE;
  gint sel_emit, sel_graph = -1, hov_emit, hov_graph = -1;
  guint n_lit = 0, least = 0;
  double crowd = 1.0;
  guint8 *near = NULL;

  if (!st || !g) return;

  n = cmacs_graph_n_nodes (g);
  m = cmacs_graph_n_edges (g);

  for (i = 0; i < n; i++)
    if (emitted_node_flags (r, st, i) & CMACS_LIBREGNUM_NODE_MATCH)
      { any_match = TRUE; break; }

  /* The selection is a SCENE index; edges are indexed by GRAPH index,
     and emission order is not graph order once anything is collapsed --
     so map back rather than comparing the two directly. */
  sel_emit = cmacs_libregnum_render_ctx_get_selected (r);
  if (sel_emit >= 0 && st->node_emit)
    for (i = 0; i < st->node_emit->len; i++)
      if (g_array_index (st->node_emit, gint32, i) == sel_emit)
        { sel_graph = i; break; }
  if (sel_graph < 0) sel_emit = -1;
  hov_emit = cmacs_libregnum_render_ctx_get_hovered (r);
  if (hov_emit >= 0 && st->node_emit)
    for (i = 0; i < st->node_emit->len; i++)
      if (g_array_index (st->node_emit, gint32, i) == hov_emit)
        { hov_graph = (gint) i; break; }

  /* The selection's neighbourhood, computed ONCE and up front: 2 for
     the selection subtree, 1 for a node one visible edge away.  Both
     the colouring below and the NEIGHBOUR labels read from this, which
     is also what fixes a subtle latency the old order had -- flags were
     written after the colouring loop had already read them, so every
     repaint coloured from the PREVIOUS selection's neighbourhood and
     converged a frame late. */
  if (sel_graph >= 0)
    {
      near = g_new0 (guint8, n ? n : 1);
      for (i = 0; i < n; i++)
        if (node_in_selection (g, sel_graph, i))
          near[i] = 2;
      for (i = 0; i < m; i++)
        {
          CmacsGraphEdge *e = cmacs_graph_edge (g, i);
          CmacsGraphNode *ea, *eb;
          guint other;

          if (!e) continue;
          ea = cmacs_graph_node (g, e->a);
          eb = cmacs_graph_node (g, e->b);
          if (!ea || !eb || !ea->visible || !eb->visible) continue;
          if ((near[e->a] == 2) == (near[e->b] == 2)) continue;
          n_lit++;
          other = (near[e->a] == 2) ? e->b : e->a;
          if (near[other] == 0) near[other] = 1;
        }
    }

  /* A note has a handful of links and a department a thousand.  Lit at the
     same strength the thousand are a white-out, so they share the light. */
  if (n_lit > 24) crowd = MAX (sqrt (24.0 / (double) n_lit), 0.16);

  if (near) least = neighbour_threshold (g, near);

  /* Flag the selection's neighbours, which is what gets their names
     drawn: a lit rope running off to an unlabelled dot says something is
     connected without saying what, which is half an answer.
     Cleared first, so a previous selection's neighbours do not keep
     their labels after the selection moves. */
  cmacs_libregnum_render_ctx_clear_node_flags
    (r, CMACS_LIBREGNUM_NODE_NEIGHBOUR);
  if (near)
    for (i = 0; i < n; i++)
      if (near[i] == 1 && cmacs_graph_node (g, i)->edge_count >= least)
        {
          gint oe = cmacs_secondbrain_scene_emit_index (r, i);
          if (oe >= 0)
            cmacs_libregnum_render_ctx_set_node_flags
              (r, oe,
               cmacs_libregnum_render_ctx_get_node_flags (r, oe)
               | CMACS_LIBREGNUM_NODE_NEIGHBOUR);
        }

  for (i = 0; i < n && node_i < st->node_shapes->len; i++)
    {
      CmacsGraphNode *nd = cmacs_graph_node (g, i);
      LrgShape3D *shape;
      guint flags;
      guint8 cr, cg, cb, ca;
      gint32 orb, glow, ring;
      gboolean fdim, dimmed;
      CmacsSbKind kind;

      if (!nd || !nd->visible) continue;
      shape = g_ptr_array_index (st->node_shapes, node_i);
      orb = (st->node_orb && node_i < st->node_orb->len)
              ? g_array_index (st->node_orb, gint32, node_i) : -1;
      glow = (st->node_glow && node_i < st->node_glow->len)
               ? g_array_index (st->node_glow, gint32, node_i) : -1;
      ring = (st->node_ring && node_i < st->node_ring->len)
               ? g_array_index (st->node_ring, gint32, node_i) : -1;
      node_i++;
      if (!shape && orb < 0 && glow < 0) continue;

      kind = kind_of (nd);
      flags = emitted_node_flags (r, st, i);
      /* A filtered-out node is painted dim, not flagged dim: the DIM
         flag belongs to search, and a match beats a filter -- a search
         hit outside the filtered ring should still light up, because
         you searched for it. */
      fdim = node_filtered_out (st, g, near, i);
      dimmed = (fdim || (flags & CMACS_LIBREGNUM_NODE_DIM))
               && !(flags & CMACS_LIBREGNUM_NODE_MATCH);
      unpack_rgba (nd->rgba ? nd->rgba
                            : cmacs_sb_ring_color ((CmacsSbRing) nd->ring),
                   &cr, &cg, &cb, &ca);

      /* An orb answers to the same flags -- searching must dim it and a
         match must accent it, exactly as for a geometry glyph.  A dimmed
         one is translucent, which the renderer draws after the links. */
      if (orb >= 0)
        {
          guint8 tr = cr, tg = cg, tb = cb, ta = ca;

          if (flags & CMACS_LIBREGNUM_NODE_MATCH)
            { tr = 255; tg = 210; tb = 74; ta = 255; }
          else if (dimmed)
            { tr = (guint8) (cr / 3); tg = (guint8) (cg / 3);
              tb = (guint8) (cb / 3); ta = 90; }
          else if ((flags & (CMACS_LIBREGNUM_NODE_NEIGHBOUR
                             | CMACS_LIBREGNUM_NODE_CURSOR))
                   && kind != CMACS_SB_KIND_HUB)
            { tr = bump (cr); tg = bump (cg); tb = bump (cb); ta = 255; }

          cmacs_libregnum_render_ctx_set_orb_color
            (r, orb,
             ((guint32) tr << 24) | ((guint32) tg << 16)
             | ((guint32) tb << 8) | (guint32) ta);
          /* A leaf is a few pixels across, and the one you are on should
             not have to be looked for inside its own ring. */
          cmacs_libregnum_render_ctx_set_orb_radius
            (r, orb, nd->radius
                     * (kind == CMACS_SB_KIND_HUB ? 1.0f
                        : (gint) i == sel_graph ? 1.5f
                        : (gint) i == hov_graph
                          || (flags & CMACS_LIBREGNUM_NODE_CURSOR) ? 1.3f
                        : 1.0f));
          cmacs_libregnum_render_ctx_set_orb_material
            (r, orb,
             dimmed ? 0.0f
             : (gint) i == sel_graph
               ? (kind == CMACS_SB_KIND_HUB ? 0.35f : 0.62f)
             : (gint) i == hov_graph ? 0.45f
             : (flags & (CMACS_LIBREGNUM_NODE_MATCH
                         | CMACS_LIBREGNUM_NODE_CURSOR)) ? 0.35f
             : (flags & CMACS_LIBREGNUM_NODE_NEIGHBOUR) ? 0.22f : 0.0f,
             (kind == CMACS_SB_KIND_HUB || kind == CMACS_SB_KIND_CENTRE)
               && !dimmed ? 1.0f : 0.0f);
        }

      if (ring >= 0)
        {
          guint32 base = ((guint32) cr << 24) | ((guint32) cg << 16)
                         | ((guint32) cb << 8);
          if (flags & CMACS_LIBREGNUM_NODE_MATCH) base = 0xFFD24A00u;
          cmacs_libregnum_render_ctx_set_ring_color
            (r, ring,
             base | (dimmed ? 26u
                     : (near && near[i] == 2) || (gint) i == hov_graph
                       ? 235u : SB_HUB_RING),
             base | (dimmed ? 4u : SB_HUB_FILL));
        }

      /* The glow answers to the same states, in intensity: additive
         blending means alpha IS brightness here.  The selection
         breathes -- its halo swells and settles on the same clock as
         the rope light, which is what makes "this one" unmistakable in
         a field of steady lights.  apply_flags runs every pulse frame
         while a selection exists, so the clock is already ticking. */
      if (glow >= 0)
        {
          gboolean landmark = (kind == CMACS_SB_KIND_HUB
                               || kind == CMACS_SB_KIND_CENTRE);
          guint8 gr = cr, gg = cg, gb = cb;
          guint8 galpha = landmark ? SB_GLOW_HUB : SB_GLOW_LEAF;

          if (flags & CMACS_LIBREGNUM_NODE_MATCH)
            { gr = 255; gg = 210; gb = 74; galpha = 110; }
          else if (dimmed)
            galpha = 0;
          else if ((gint) i == sel_graph || (near && near[i] == 2 && landmark))
            {
              double pulse = 0.5 + 0.5 * sin (st->link_phase * 2.0);
              galpha = (guint8) (80.0 + 60.0 * pulse);
            }
          else if ((gint) i == hov_graph)
            galpha = 100;
          else if (flags & (CMACS_LIBREGNUM_NODE_NEIGHBOUR
                            | CMACS_LIBREGNUM_NODE_CURSOR))
            galpha = 62;

          cmacs_libregnum_render_ctx_set_billboard_color
            (r, glow,
             ((guint32) gr << 24) | ((guint32) gg << 16)
             | ((guint32) gb << 8) | (guint32) galpha);
        }
      if (!shape) continue;

      if (flags & CMACS_LIBREGNUM_NODE_MATCH)
        {
          /* One accent for every hit, so the eye groups them. */
          g_autoptr (GrlColor) col = grl_color_new (255, 210, 74, 255);
          lrg_shape_set_color (LRG_SHAPE (shape), col);
        }
      else if (dimmed)
        {
          g_autoptr (GrlColor) col =
            grl_color_new ((guint8) (cr / 3), (guint8) (cg / 3),
                           (guint8) (cb / 3), 90);
          lrg_shape_set_color (LRG_SHAPE (shape), col);
        }
      else if (flags & (CMACS_LIBREGNUM_NODE_NEIGHBOUR
                            | CMACS_LIBREGNUM_NODE_CURSOR))
        {
          /* Brightened rather than recoloured, so it still reads as
             its own ring. */
          g_autoptr (GrlColor) col =
            grl_color_new (bump (cr), bump (cg), bump (cb), 255);
          lrg_shape_set_color (LRG_SHAPE (shape), col);
        }
      else
        {
          g_autoptr (GrlColor) col = grl_color_new (cr, cg, cb, ca);
          lrg_shape_set_color (LRG_SHAPE (shape), col);
        }
    }

  for (i = 0; i < m && i < st->edge_link->len; i++)
    {
      CmacsGraphEdge *e = cmacs_graph_edge (g, i);
      gint32 link = g_array_index (st->edge_link, gint32, i);
      guint8 *flip = &g_array_index (st->edge_flip, guint8, i);
      CmacsGraphNode *ea, *eb;
      guint fa, fb;
      guint32 ca, cb;
      guint8 alpha = edge_rest_alpha (m);
      float width = SB_EDGE_WIDTH;
      gboolean at_a, at_b;

      if (!e || link < 0) continue;
      ea = cmacs_graph_node (g, e->a);
      eb = cmacs_graph_node (g, e->b);
      if (!ea || !eb) continue;

      /* A link touching the selection is THE thing you asked about, so
         it is lit and the rest recede.  At rest every link is drawn the
         same, which is honest but useless once there are more than a few
         hundred of them: the answer to "what is this note connected to"
         is invisible inside its own hairball.
         Lights run along it, outward from the selection whichever way
         the graph happened to store the link: motion separates the ropes
         of a bundle, and the direction says whose they are. */
      at_a = near && near[e->a] == 2;
      at_b = near && near[e->b] == 2;
      if (at_a || at_b)
        {
          double dx = (double) ea->x - (double) eb->x;
          double dy = (double) ea->y - (double) eb->y;
          double dz = (double) ea->z - (double) eb->z;
          double len = sqrt (dx * dx + dy * dy + dz * dz);
          double gap = MAX (st->reach / 24.0, 1.0);
          double beads = CLAMP (crowd * len / (SB_BEAD_GAPS * 6.0 * gap),
                                1.0, (double) SB_BEADS_MAX);
          guint8 back = (at_b && !at_a) ? 1 : 0;

          if (*flip != back) { *flip = back; place_link (r, st, g, i); }
          edge_colors (e, back ? eb : ea, back ? ea : eb,
                       (guint8) (215.0 * crowd), &ca, &cb);
          cmacs_libregnum_render_ctx_style_link
            (r, link, (float) (1.1 + 1.0 * crowd), ca, cb, (float) beads);
          continue;
        }

      fa = emitted_node_flags (r, st, e->a);
      fb = emitted_node_flags (r, st, e->b);

      /* An edge between two dimmed nodes is noise; one touching a match
         is context worth seeing, and so is one touching what the pointer
         or the keyboard stands on. */
      if (any_match)
        {
          gboolean hit = ((fa | fb) & CMACS_LIBREGNUM_NODE_MATCH) != 0;
          alpha = hit ? 150 : 7;
          width = hit ? 1.5f : 1.0f;
        }
      else if ((gint) e->a == hov_graph || (gint) e->b == hov_graph
               || ((fa | fb) & CMACS_LIBREGNUM_NODE_CURSOR))
        { alpha = 170; width = 1.7f; }
      else if (sel_graph >= 0)
        alpha = MIN (alpha, 11);        /* recede, but do not vanish */

      /* An edge with a filtered-out endpoint is part of what the filter
         asked to remove; leaving it at full strength redraws the very
         clutter the filter exists to cut.  Near-invisible rather than
         skipped, so the structure is still faintly there. */
      if (node_filtered_out (st, g, near, e->a)
          || node_filtered_out (st, g, near, e->b))
        alpha = MIN (alpha, 4);

      if (*flip) { *flip = 0; place_link (r, st, g, i); }
      edge_colors (e, ea, eb, alpha, &ca, &cb);
      cmacs_libregnum_render_ctx_style_link (r, link, width, ca, cb, 0.0f);
    }

  cmacs_libregnum_render_ctx_set_link_phase (r, st->link_phase * 0.35);
  g_free (near);
}

/* Is node I the selection, or inside it?
 *
 * Inside it matters because selecting a DEPARTMENT should light what the
 * department is connected to.  A hub carries no org-roam links of its
 * own -- only its members do -- so comparing against the selected node
 * alone lights nothing at all, which is exactly how this looked when it
 * was first wired up. */
static gboolean
node_in_selection (CmacsGraph *g, gint sel, guint i)
{
  gint cur = (gint) i, guard = 0;

  if (sel < 0) return FALSE;
  while (guard++ < 64)
    {
      CmacsGraphNode *nd;
      if (cur == sel) return TRUE;
      nd = cmacs_graph_node (g, (guint) cur);
      if (!nd || nd->parent < 0) return FALSE;
      cur = nd->parent;
    }
  return FALSE;
}

/* ── Camera ───────────────────────────────────────────────────────── */

void
cmacs_secondbrain_scene_set_projection (CmacsLibregnumRenderCtx *r,
                                        gboolean flat)
{
  LrgCamera3D *cam;
  SceneState *st = scene_state (r, TRUE);

  if (!r) return;
  st->flat = flat;

  cam = (LrgCamera3D *) cmacs_libregnum_render_ctx_get_camera (r);
  if (!cam) return;

  /* PERSPECTIVE in both views, locked head-on for the flat one.
     Orthographic is the obvious choice and is unusable: raylib
     overloads `fovy' to mean the view volume's world height when the
     projection is orthographic, while graylib's set_fovy asserts
     `fovy < 180' -- a constraint that only makes sense for an angle.
     A graph wider than 180 world units then cannot be framed at all,
     silently, once per frame.  (Same reasoning, and the same fix, as
     roamgraph.) */
  lrg_camera3d_set_projection (cam, LRG_PROJECTION_PERSPECTIVE);

  if (flat)
    {
      /* X right, Y up: the conventional 2D reading, matching the
         layout's DIMS == 2, which snaps z to 0. */
      lrg_camera3d_set_up_xyz (cam, 0.0f, 1.0f, 0.0f);
      lrg_camera3d_set_fovy (cam, SB_FOV);
    }
  /* Concentric rings viewed head-on have nothing to orbit around, and
     tumbling them only reveals that they are coplanar. */
  cmacs_libregnum_render_ctx_set_orbit_locked (r, flat);
}

gboolean
cmacs_secondbrain_scene_flat_p (CmacsLibregnumRenderCtx *r)
{
  SceneState *st = scene_state (r, FALSE);
  return st ? st->flat : FALSE;
}

void
cmacs_secondbrain_scene_set_shading (CmacsLibregnumRenderCtx *r, gboolean on)
{
  SceneState *st = scene_state (r, TRUE);
  if (st) st->shading = on;
}

void
cmacs_secondbrain_scene_set_glow (CmacsLibregnumRenderCtx *r, gboolean on)
{
  SceneState *st = scene_state (r, TRUE);
  if (st) st->glow = on;
}

void
cmacs_secondbrain_scene_set_dressing (CmacsLibregnumRenderCtx *r, gboolean on)
{
  SceneState *st = scene_state (r, TRUE);
  if (st) st->dressing = on;
}

gboolean
cmacs_secondbrain_scene_dressing_p (CmacsLibregnumRenderCtx *r)
{
  SceneState *st = scene_state (r, FALSE);
  return st ? st->dressing : FALSE;
}

void
cmacs_secondbrain_scene_set_isolate (CmacsLibregnumRenderCtx *r, gboolean on)
{
  SceneState *st = scene_state (r, TRUE);
  if (st) st->isolate = on;
}

gboolean
cmacs_secondbrain_scene_isolate_p (CmacsLibregnumRenderCtx *r)
{
  SceneState *st = scene_state (r, FALSE);
  return st ? st->isolate : FALSE;
}

void
cmacs_secondbrain_scene_set_keep_set (CmacsLibregnumRenderCtx *r,
                                      const char *const *ids, guint n)
{
  SceneState *st = scene_state (r, TRUE);
  guint i;

  if (!st) return;
  if (st->keep) g_hash_table_unref (st->keep);
  st->keep = NULL;
  if (!ids) return;
  /* An EMPTY set is a real filter that keeps nothing -- the honest
     answer to "show me the nodes tagged X" when nothing is.  NULL ids
     is the only way to say "no filter". */
  st->keep = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, NULL);
  for (i = 0; i < n; i++)
    if (ids[i]) g_hash_table_add (st->keep, g_strdup (ids[i]));
}

gboolean
cmacs_secondbrain_scene_keep_set_p (CmacsLibregnumRenderCtx *r)
{
  SceneState *st = scene_state (r, FALSE);
  return st && st->keep != NULL;
}

void
cmacs_secondbrain_scene_set_ring_filter (CmacsLibregnumRenderCtx *r,
                                         gint ring)
{
  SceneState *st = scene_state (r, TRUE);
  if (!st) return;
  st->ring_filter = (ring >= 0 && ring < CMACS_SB_RING_COUNT) ? ring : -1;
}

gint
cmacs_secondbrain_scene_ring_filter (CmacsLibregnumRenderCtx *r)
{
  SceneState *st = scene_state (r, FALSE);
  return st ? st->ring_filter : -1;
}

void
cmacs_secondbrain_scene_set_link_phase (CmacsLibregnumRenderCtx *r,
                                        double phase)
{
  SceneState *st = scene_state (r, TRUE);
  if (st) st->link_phase = phase;
}

gint
cmacs_secondbrain_scene_emit_index (CmacsLibregnumRenderCtx *r, guint i)
{
  SceneState *st = scene_state (r, FALSE);
  if (!st || !st->node_emit || i >= st->node_emit->len) return -1;
  return g_array_index (st->node_emit, gint32, i);
}

gboolean
cmacs_secondbrain_scene_focus_node (CmacsLibregnumRenderCtx *r, guint i)
{
  gint e = cmacs_secondbrain_scene_emit_index (r, i);
  if (e < 0) return FALSE;
  cmacs_libregnum_render_ctx_focus_node (r, e);
  return TRUE;
}

void
cmacs_secondbrain_scene_set_view (CmacsLibregnumRenderCtx *r,
                                  double azimuth, double elevation)
{
  SceneState *st = scene_state (r, TRUE);
  if (!st) return;
  st->azimuth = azimuth;
  /* Short of straight down, where which way is up is anybody's guess. */
  st->elevation = CLAMP (elevation, -1.45, 1.45);
}

void
cmacs_secondbrain_scene_set_bundling (CmacsLibregnumRenderCtx *r,
                                      double amount)
{
  SceneState *st = scene_state (r, TRUE);
  if (st) st->bundle = CLAMP (amount, 0.0, 1.0);
}

void
cmacs_secondbrain_scene_fit (CmacsLibregnumRenderCtx *r, CmacsGraph *g,
                             CmacsGraphLayout *layout)
{
  SceneState *st = scene_state (r, TRUE);
  CmacsGraphFrame want = { 0 };
  double pos[3] = { 0.0, 0.0, 20.0 }, at[3] = { 0.0, 0.0, 0.0 };
  int vw = 0, vh = 0;

  if (!r || !g) return;
  cmacs_libregnum_render_ctx_get_size (r, &vw, &vh);
  want.flat = st->flat;
  want.azimuth = st->azimuth;
  want.elevation = st->elevation;
  want.fov = SB_FOV * G_PI / 180.0;
  want.aspect = (vw > 0 && vh > 0) ? (double) vw / (double) vh : 1.6;
  want.margin = 1.01;
  want.headroom = 0.025;

  /* Frames where a running tween is going, so a map that is unfolding
     unfolds into the picture rather than out of it. */
  (void) cmacs_graph_layout_frame (layout, g, &want, pos, at);
  cmacs_libregnum_render_ctx_set_camera_state (r, pos[0], pos[1], pos[2],
                                               at[0], at[1], at[2], SB_FOV);
}

#endif /* HAVE_CMACS_SECONDBRAIN */
