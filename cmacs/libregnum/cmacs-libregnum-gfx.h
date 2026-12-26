/* cmacs-libregnum-gfx.h --- GPU passes of the libregnum view renderer.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * An implementation header: every definition is static, and exactly one
 * file includes it, cmacs-libregnum-render.c.  It is a header rather
 * than a translation unit because render.c is compiled twice -- into
 * Emacs, and into the standalone screensaver renderer -- and a second
 * object would have to be named in both builds.
 *
 * What is here is the part of the renderer that talks to the GPU about
 * MANY things at once: the multisampled target, lit spheres, links,
 * rings, dust lanes, stars and the sky.  Each is one program and one
 * instance buffer, so a map of four thousand notes is a handful of draw
 * calls and the CPU touches no vertex.
 *
 * Every program is built on first use and kept for the life of the
 * process, like the shared window whose context it lives in.  A pass
 * whose program cannot be built reports so and the caller falls back or
 * leaves the pass out; nothing here signals.
 *
 * Discipline shared by all passes: flush rlgl's batch before touching GL
 * state, and leave blending, culling and the depth mask as raylib's 3D
 * mode has them. */

#ifndef CMACS_LIBREGNUM_GFX_H
#define CMACS_LIBREGNUM_GFX_H

#include <raylib.h>
#include <rlgl.h>
#include <GL/gl.h>
#include <glib.h>
#include <math.h>
#include <stddef.h>
#include <string.h>

/* ── Entry points rlgl does not wrap ─────────────────────────────── */

/* gl.h's names for what multisampling needs; the functions come from
   rlGetProcAddress, the way libregnum's own GPU code gets them. */
#ifndef GL_RENDERBUFFER
# define GL_RENDERBUFFER         0x8D41
#endif
#ifndef GL_READ_FRAMEBUFFER
# define GL_READ_FRAMEBUFFER     0x8CA8
# define GL_DRAW_FRAMEBUFFER     0x8CA9
#endif
#ifndef GL_FRAMEBUFFER
# define GL_FRAMEBUFFER          0x8D40
#endif
#ifndef GL_COLOR_ATTACHMENT0
# define GL_COLOR_ATTACHMENT0    0x8CE0
#endif
#ifndef GL_DEPTH_ATTACHMENT
# define GL_DEPTH_ATTACHMENT     0x8D00
#endif
#ifndef GL_MAX_SAMPLES
# define GL_MAX_SAMPLES          0x8D57
#endif
#ifndef GL_DEPTH_COMPONENT24
# define GL_DEPTH_COMPONENT24    0x81A6
#endif
#ifndef GL_RGBA16F
# define GL_RGBA16F              0x881A
#endif

typedef struct
{
  gboolean tried, ok;
  void (*GenRenderbuffers) (GLsizei, GLuint *);
  void (*DeleteRenderbuffers) (GLsizei, const GLuint *);
  void (*BindRenderbuffer) (GLenum, GLuint);
  void (*RenderbufferStorageMultisample) (GLenum, GLsizei, GLenum,
                                          GLsizei, GLsizei);
  void (*FramebufferRenderbuffer) (GLenum, GLenum, GLenum, GLuint);
} GfxGl;

static GfxGl gfx_gl;

static gboolean
gfx_gl_load (void)
{
  if (gfx_gl.tried) return gfx_gl.ok;
  gfx_gl.tried = TRUE;
#define GFX_LOAD(field, name) \
  gfx_gl.field = (__typeof__ (gfx_gl.field)) rlGetProcAddress (name)
  GFX_LOAD (GenRenderbuffers, "glGenRenderbuffers");
  GFX_LOAD (DeleteRenderbuffers, "glDeleteRenderbuffers");
  GFX_LOAD (BindRenderbuffer, "glBindRenderbuffer");
  GFX_LOAD (RenderbufferStorageMultisample,
            "glRenderbufferStorageMultisample");
  GFX_LOAD (FramebufferRenderbuffer, "glFramebufferRenderbuffer");
#undef GFX_LOAD
  gfx_gl.ok = (gfx_gl.GenRenderbuffers && gfx_gl.DeleteRenderbuffers
               && gfx_gl.BindRenderbuffer
               && gfx_gl.RenderbufferStorageMultisample
               && gfx_gl.FramebufferRenderbuffer);
  return gfx_gl.ok;
}

/* ── Multisampled target ─────────────────────────────────────────── */

/* The scene is drawn into this and resolved into the view's texture.
   SAMPLES is what was obtained, 0 when there is none. */
typedef struct
{
  guint fbo;
  guint color, depth;     /* renderbuffers */
  int   w, h, samples;
  gboolean hdr;           /* floating point */
  int   failed;           /* the request that did not work, so it is not
                             tried again every frame; 0 = none */
} GfxMsaa;

static void
gfx_msaa_free (GfxMsaa *m)
{
  /* rlUnloadFramebuffer looks up the depth attachment and deletes it
     along with the framebuffer, so only the colour one is ours. */
  if (m->fbo) rlUnloadFramebuffer (m->fbo);
  if (m->color && gfx_gl.ok) gfx_gl.DeleteRenderbuffers (1, &m->color);
  m->fbo = m->color = m->depth = 0;
  m->w = m->h = m->samples = 0;
}

/* Make M a W x H target of at most WANT samples, floating point when HDR
   (it is resolved by a blit, so it has to match what it goes to).  FALSE when multisampling
   is off or not to be had -- the caller then draws straight into the
   view's texture, which is what every frame did before. */
static gboolean
gfx_msaa_ensure (GfxMsaa *m, int w, int h, int want, gboolean hdr)
{
  GLint most = 0;
  int got;

  if (want < 2)
    {
      if (m->fbo) gfx_msaa_free (m);
      return FALSE;
    }
  if (m->failed == want && m->hdr == hdr) return FALSE;
  if (!gfx_gl_load ()) return FALSE;

  glGetIntegerv (GL_MAX_SAMPLES, &most);
  got = MIN (want, most);
  if (got < 2) return FALSE;
  if (m->fbo && m->w == w && m->h == h && m->samples == got
      && m->hdr == hdr)
    return TRUE;

  gfx_msaa_free (m);
  m->hdr = hdr;
  m->fbo = rlLoadFramebuffer ();
  if (m->fbo == 0) { m->failed = want; return FALSE; }

  gfx_gl.GenRenderbuffers (1, &m->color);
  gfx_gl.BindRenderbuffer (GL_RENDERBUFFER, m->color);
  gfx_gl.RenderbufferStorageMultisample (GL_RENDERBUFFER, got,
                                         hdr ? GL_RGBA16F : GL_RGBA8, w, h);
  gfx_gl.GenRenderbuffers (1, &m->depth);
  gfx_gl.BindRenderbuffer (GL_RENDERBUFFER, m->depth);
  gfx_gl.RenderbufferStorageMultisample (GL_RENDERBUFFER, got,
                                         GL_DEPTH_COMPONENT24, w, h);
  gfx_gl.BindRenderbuffer (GL_RENDERBUFFER, 0);

  rlEnableFramebuffer (m->fbo);
  gfx_gl.FramebufferRenderbuffer (GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                  GL_RENDERBUFFER, m->color);
  gfx_gl.FramebufferRenderbuffer (GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT,
                                  GL_RENDERBUFFER, m->depth);
  if (!rlFramebufferComplete (m->fbo))
    {
      rlDisableFramebuffer ();
      gfx_msaa_free (m);
      m->failed = want;
      return FALSE;
    }
  rlDisableFramebuffer ();
  m->w = w; m->h = h; m->samples = got;
  m->failed = 0;
  return TRUE;
}

/* Resolve M into the framebuffer DST and leave DST bound. */
static void
gfx_msaa_resolve (GfxMsaa *m, guint dst)
{
  rlDrawRenderBatchActive ();
  rlBindFramebuffer (GL_READ_FRAMEBUFFER, m->fbo);
  rlBindFramebuffer (GL_DRAW_FRAMEBUFFER, dst);
  rlBlitFramebuffer (0, 0, m->w, m->h, 0, 0, m->w, m->h,
                     GL_COLOR_BUFFER_BIT);
  rlEnableFramebuffer (dst);
}

/* Set the bound target's alpha to 1 everywhere.
 *
 * Alpha blending leaves the destination's alpha below 1 wherever
 * something translucent was drawn, and the picture is then painted over
 * the Emacs frame, or written to a PNG, as ARGB: the frame shines
 * through it, and a PNG writer dividing by that alpha turns a pale blue
 * line green.  A view is opaque. */
static void
gfx_seal_alpha (void)
{
  rlDrawRenderBatchActive ();
  rlColorMask (false, false, false, true);
  glClearColor (0.0f, 0.0f, 0.0f, 1.0f);
  glClear (GL_COLOR_BUFFER_BIT);
  rlColorMask (true, true, true, true);
}

/* ── Programs ────────────────────────────────────────────────────── */

typedef enum
{
  GFX_ORB, GFX_LINK, GFX_RING, GFX_DUST, GFX_DUST_MAP, GFX_STAR, GFX_SKY,
  GFX_SKY_VIEW,
  GFX_N_PROGRAMS
} GfxProgramId;

/* The uniforms, by one shared enumeration: a program that lacks one has
   -1 there, which GL ignores on upload. */
typedef enum
{
  GFX_U_VIEW, GFX_U_PROJ, GFX_U_EYE, GFX_U_KEY, GFX_U_PX, GFX_U_FOCAL,
  GFX_U_TIME, GFX_U_PHASE, GFX_U_TOP, GFX_U_BOTTOM, GFX_U_ASPECT,
  GFX_U_MODE, GFX_U_RIGHT, GFX_U_UP, GFX_U_FWD, GFX_U_AXIS, GFX_U_SCALE,
  GFX_U_AMOUNT,
  GFX_N_UNIFORMS
} GfxUniform;

static const char *const gfx_uniform_names[GFX_N_UNIFORMS] = {
  "uView", "uProj", "uEye", "uKey", "uPx", "uFocal",
  "uTime", "uPhase", "uTop", "uBottom", "uAspect",
  "uMode", "uRight", "uUp", "uFwd", "uAxis", "uScale", "uAmount"
};

typedef struct
{
  gboolean tried;
  guint    id;                    /* 0 = could not be built */
  int      loc[GFX_N_UNIFORMS];
} GfxProgram;

static GfxProgram gfx_programs[GFX_N_PROGRAMS];

#define GFX_GLSL "#version 330\n"

/* Value noise and its octaves, shared by the sky and the dust.  The
   lattice hash is integer arithmetic: the usual fract(sin()) one gives
   different clouds on different drivers. */
#define GFX_NOISE \
  "float hash(ivec3 p){\n" \
  "  uint h=uint(p.x)*374761393u+uint(p.y)*668265263u+uint(p.z)*2147483647u;\n" \
  "  h=(h^(h>>13))*1274126177u; h^=h>>16;\n" \
  "  return float(h&0xffffffu)/16777215.0;\n" \
  "}\n" \
  "float noise(vec3 p){\n" \
  "  ivec3 i=ivec3(floor(p)); vec3 f=fract(p);\n" \
  "  f=f*f*f*(f*(f*6.0-15.0)+10.0);\n" \
  "  return mix(mix(mix(hash(i),hash(i+ivec3(1,0,0)),f.x),\n" \
  "                 mix(hash(i+ivec3(0,1,0)),hash(i+ivec3(1,1,0)),f.x),f.y),\n" \
  "             mix(mix(hash(i+ivec3(0,0,1)),hash(i+ivec3(1,0,1)),f.x),\n" \
  "                 mix(hash(i+ivec3(0,1,1)),hash(i+ivec3(1,1,1)),f.x),f.y),f.z);\n" \
  "}\n" \
  "float fbm(vec3 p,int n){\n" \
  "  float a=0.5,s=0.0,t=0.0;\n" \
  "  for(int i=0;i<n;i++){ s+=a*noise(p); t+=a; a*=0.5; p=p*2.03+vec3(17.1,3.7,9.2); }\n" \
  "  return s/t;\n" \
  "}\n"

/* ORB: a ball of coloured glass, or a cut stone.  Everything is per
   pixel, from the true normal, so the mesh only has to be round enough
   for its outline. */
static const char gfx_orb_vs[] =
  GFX_GLSL
  "layout(location=0) in vec3 aPos;\n"
  "layout(location=1) in vec4 iSphere;\n"
  "layout(location=2) in vec4 iColor;\n"
  "layout(location=3) in vec4 iMat;\n"
  "uniform mat4 uView; uniform mat4 uProj; uniform float uPx;\n"
  "flat out vec4 vColor; flat out vec4 vMat; flat out float vSize;\n"
  "out vec3 vN; out vec3 vP;\n"
  "void main(){\n"
  "  float dist=max(-(uView*vec4(iSphere.xyz,1.0)).z,0.001);\n"
  /* never smaller than a dot: a node that drops below a pixel blinks in
     and out as the view turns */
  "  float r=max(iSphere.w,1.4*uPx*dist);\n"
  "  vSize=r/(uPx*dist);\n"
  "  vP=iSphere.xyz+aPos*r; vN=aPos; vColor=iColor; vMat=iMat;\n"
  "  gl_Position=uProj*uView*vec4(vP,1.0);\n"
  "}\n";

/* vMat: x self-light 0..1, y landmark 0..1, z faceted, w seed.

   The colour is the category, so whatever the light does the ball has to
   stay that colour: the glass is dyed, and only the highlights are not.

   Glass is what light does INSIDE.  The view ray is bent where it enters
   and followed to where it leaves; what it passes near decides the
   picture.  A node has a lit core, off centre as the ball turns, and a
   bright patch on the side away from the light, where a ball focuses it.
   A landmark has a slow cloud of light instead, marched through.

   A node a few pixels across has room for none of that and gets the
   plain lit ball; vSize, its radius in pixels, fades one into the other.

   Values above 1 are meant: the view is drawn in floating point when it
   blooms, and what is above 1 is what blooms. */
static const char gfx_orb_fs[] =
  GFX_GLSL GFX_NOISE
  "flat in vec4 vColor; flat in vec4 vMat; flat in float vSize;\n"
  "in vec3 vN; in vec3 vP;\n"
  "uniform vec3 uEye; uniform vec3 uKey; uniform float uTime;\n"
  "out vec4 oColor;\n"
  "vec3 plain(vec3 base,vec3 N,float key,float ndv,float ndh,float sky){\n"
  "  vec3 c=base*mix(vec3(0.20,0.19,0.25),vec3(0.34,0.36,0.42),sky);\n"
  "  c+=base*(0.66*key+0.20*ndv);\n"
  "  c+=(base*0.55+vec3(0.10,0.13,0.20))*pow(1.0-ndv,3.0)*(0.35+0.65*sky);\n"
  "  return c+vec3(1.0,0.98,0.94)*(0.62*pow(ndh,70.0)+0.13*pow(ndh,9.0));\n"
  "}\n"
  /* the light inside a landmark: a cloud wound round its axis, faster
     near the middle, and threads where it is folded */
  "vec3 plasma(vec3 base,vec3 dye,vec3 N,vec3 T,float len){\n"
  "  float seed=vMat.w*61.0, lit=0.0, thread=0.0;\n"
  "  for(int i=0;i<9;i++){\n"
  "    vec3 q=N+T*len*(float(i)+0.5)/9.0; float d=length(q);\n"
  "    float a=(1.0-d)*3.2+uTime*0.22+seed; float s=sin(a), c=cos(a);\n"
  "    q=vec3(q.x*c-q.z*s,q.y,q.x*s+q.z*c);\n"
  "    float f=clamp(fbm(q*vec3(2.3,3.4,2.3)+vec3(seed,uTime*0.05,seed*0.7),3),0.0,1.0);\n"
  "    float in0=1.0-smoothstep(0.55,1.0,d);\n"
  "    lit+=smoothstep(0.46,0.78,f)*in0;\n"
  "    thread+=pow(1.0-abs(2.0*f-1.0),11.0)*in0;\n"
  "  }\n"
  "  lit/=9.0; thread/=9.0;\n"
    /* and a heart, which is what makes it a lamp and not a picture */
  "  float off=length(cross(N,T)), heart=exp(-16.0*off*off);\n"
  "  return dye*(0.16+2.6*lit)+base*1.5*thread*thread\n"
  "         +mix(base,vec3(1.0),0.35*heart)*heart*(0.75+1.6*lit);\n"
  "}\n"
  "void main(){\n"
  "  vec3 N=normalize(vN), V=normalize(uEye-vP);\n"
  "  bool stone=vMat.z>0.5;\n"
  /* a faceted solid: the normal of the face, not of the ball round it */
  "  if(stone){ N=normalize(cross(dFdx(vP),dFdy(vP))); if(dot(N,V)<0.0) N=-N; }\n"
  "  vec3 base=vColor.rgb, H=normalize(uKey+V), R=reflect(-V,N);\n"
  "  float ndv=clamp(dot(N,V),0.0,1.0), ndh=clamp(dot(N,H),0.0,1.0);\n"
  "  float key=smoothstep(-0.25,1.0,dot(N,uKey)), sky=0.5+0.5*N.y;\n"
  "  float fres=0.04+0.96*pow(1.0-ndv,4.0);\n"
  /* what the glass mirrors: a dark ground, a cool sky, a lamp */
  "  vec3 env=mix(vec3(0.05,0.05,0.10),vec3(0.42,0.56,0.92),smoothstep(-0.25,1.0,R.y));\n"
  "  float lamp=dot(R,uKey);\n"
  "  vec3 c;\n"
  "  if(stone){\n"
  "    float cut=0.5+0.5*sin(dot(refract(-V,N,0.62),vec3(9.0,13.0,7.0))+vMat.w*6.0);\n"
  "    c=base*(0.26+0.62*key+0.42*cut*cut)+env*fres*0.7;\n"
  "    c+=mix(base,vec3(1.0),0.45)*0.75*pow(max(lamp,0.0),18.0);\n"
  "  }else{\n"
  "    vec3 T=refract(-V,N,0.70); float len=-2.0*dot(N,T);\n"
  "    vec3 X=N+T*len;\n"
  "    float off=length(cross(N,T));\n"
  "    float core=exp(-9.0*off*off), focus=pow(max(dot(X,-uKey),0.0),5.0);\n"
    /* thick glass is a deeper colour than thin */
  "    vec3 dye=base*base/max(max(base.r,max(base.g,base.b)),0.01), deep=dye*0.34;\n"
  "    c=mix(deep,mix(dye,base,0.62)*0.90,0.12+0.62*key)+base*core*0.26;\n"
  /* a landmark in full, a well linked note in part; faded in by size,
     so that nothing switches over as the view comes nearer */
  "    float lum=vMat.y*smoothstep(6.0,10.0,vSize);\n"
  "    if(lum>0.01) c=mix(c,max(c*0.6*(1.0-vMat.y),plasma(base,dye,N,T,len)),lum);\n"
  "    c+=mix(dye,base,0.4)*0.42*focus;\n"
    /* brighter than the colour can go is still that colour */
  "    c/=mix(max(1.0,max(c.r,max(c.g,c.b))),1.0,vMat.y);\n"
  "    c=mix(c,env,fres*0.55)+(base*0.55+0.05)*pow(1.0-ndv,3.0)*(0.35+0.65*sky);\n"
  /* a film on the surface, seen where it is looked at slantwise */
  "    vec3 film=0.5+0.5*cos(6.2832*(1.35*ndv+vMat.w+vec3(0.0,0.33,0.67)));\n"
  "    c+=film*pow(1.0-ndv,2.0)*ndv*(0.22+0.38*vMat.y);\n"
  /* the lamp itself, with an edge, and the haze round it */
  "    c+=vec3(1.0,0.98,0.94)*(1.15*smoothstep(0.93,1.0,lamp)*smoothstep(0.93,1.0,lamp)+0.10*pow(ndh,14.0));\n"
  "    c=mix(plain(base,N,key,ndv,ndh,sky),c,smoothstep(3.0,8.0,vSize));\n"
  "  }\n"
  "  c=mix(c,base*(0.80+1.15*ndv*ndv)+0.16,vMat.x);\n"
  /* A bound, because one bad pixel is no longer one bad pixel: bloom
     averages it into every other. */
  "  oColor=vec4(clamp(c,0.0,6.0),vColor.a);\n"
  "}\n";

/* LINK: a ribbon along a quadratic curve, a given number of pixels wide
   and facing the eye.  Widened in view space rather than clip space, so
   one that runs past the camera clips cleanly. */
static const char gfx_link_vs[] =
  GFX_GLSL
  "layout(location=0) in vec2 aT;\n"
  "layout(location=1) in vec4 iA;\n"      /* start, width in pixels */
  "layout(location=2) in vec4 iB;\n"      /* end, style */
  "layout(location=3) in vec4 iC;\n"      /* control point, beads */
  "layout(location=4) in vec4 iColA;\n"
  "layout(location=5) in vec4 iColB;\n"
  "uniform mat4 uView; uniform mat4 uProj; uniform float uPx;\n"
  "uniform float uFocal;\n"
  "out float vT; out float vS; out float vHalf; out float vThin;\n"
  "flat out vec4 vA; flat out vec4 vB; flat out vec2 vStyle;\n"
  "void main(){\n"
  "  float t=aT.x;\n"
  "  vec3 p=mix(mix(iA.xyz,iC.xyz,t),mix(iC.xyz,iB.xyz,t),t);\n"
  "  vec3 d=mix(iC.xyz-iA.xyz,iB.xyz-iC.xyz,t);\n"
  "  if(dot(d,d)<1e-9) d=iB.xyz-iA.xyz;\n"
  "  vec4 v=uView*vec4(p,1.0); vec3 dv=mat3(uView)*d;\n"
  "  float dist=max(-v.z,0.001);\n"
  "  float w=iA.w*clamp(uFocal/dist,0.55,1.9);\n"
  /* a link tapers toward its middle; a guide (style 1) does not */
  "  if(iB.w<0.5) w*=0.62+0.38*abs(2.0*t-1.0);\n"
  "  vThin=min(w,1.0); w=max(w,1.0);\n"
  "  vHalf=0.5*w; float reach=vHalf+1.0;\n"
  "  vec3 n=cross(dv,v.xyz); float l=length(n);\n"
  "  n=(l>1e-6)?n/l:vec3(0.0);\n"
  "  v.xyz+=n*aT.y*reach*uPx*dist;\n"
  "  vS=aT.y*reach; vT=t; vA=iColA; vB=iColB; vStyle=vec2(iB.w,iC.w);\n"
  "  gl_Position=uProj*v;\n"
  "}\n";

static const char gfx_link_fs[] =
  GFX_GLSL
  "in float vT; in float vS; in float vHalf; in float vThin;\n"
  "flat in vec4 vA; flat in vec4 vB; flat in vec2 vStyle;\n"
  "uniform float uPhase;\n"
  "out vec4 oColor;\n"
  "void main(){\n"
  "  float cov=clamp(vHalf+0.5-abs(vS),0.0,1.0);\n"
  "  vec4 c=mix(vA,vB,smoothstep(0.0,1.0,vT));\n"
  "  float a=c.a*vThin;\n"
  /* fainter in the middle, and the more so the fainter it is: where many
     links cross, each has to give way, and which nodes one joins is said
     at its ends */
  "  if(vStyle.x<0.5) a*=1.0-mix(0.68,0.38,smoothstep(0.1,0.7,c.a))*sin(3.14159265*vT);\n"
  /* the travelling light: comets running from the first end to the
     second, head bright and tail fading behind it */
  "  if(vStyle.y>0.5){\n"
  "    float x=fract(vT*vStyle.y-uPhase);\n"
  "    float b=pow(x,5.0)*smoothstep(1.0,0.93,x)*1.25;\n"
  "    b*=smoothstep(0.0,0.05,vT)*smoothstep(1.0,0.95,vT);\n"
  /* as strong as the link it runs on: on one of a thousand it is a
     glint in the link's own colour, not a white dash */
  "    b=min(b,1.0); float s=smoothstep(0.05,0.75,vA.a);\n"
  "    c.rgb=mix(c.rgb,vec3(1.0),(0.12+0.60*s)*b);\n"
  "    a=mix(a,min(1.0,2.2*vA.a+0.06),b);\n"
  "  }\n"
  "  a*=cov;\n"
  "  if(a<0.002) discard;\n"
  "  oColor=vec4(c.rgb,a);\n"
  "}\n";

/* RING: a circle of constant pixel width in the plane of a normal, with
   a faint fill inside it. */
static const char gfx_ring_vs[] =
  GFX_GLSL
  "layout(location=0) in vec2 aQ;\n"
  "layout(location=1) in vec4 iC;\n"      /* centre, radius */
  "layout(location=2) in vec4 iN;\n"      /* normal, width in pixels */
  "layout(location=3) in vec4 iColor;\n"
  "layout(location=4) in vec4 iFill;\n"
  "uniform mat4 uView; uniform mat4 uProj; uniform float uPx;\n"
  "out vec2 vQ; flat out vec4 vR; flat out vec4 vColor; flat out vec4 vFill;\n"
  "void main(){\n"
  "  vec3 n=normalize(iN.xyz);\n"
  "  vec3 h=abs(n.y)<0.9?vec3(0.0,1.0,0.0):vec3(1.0,0.0,0.0);\n"
  "  vec3 u=normalize(cross(h,n)), w=cross(n,u);\n"
  "  float dist=max(-(uView*vec4(iC.xyz,1.0)).z,0.001);\n"
  "  float reach=iC.w+(iN.w+2.0)*uPx*dist;\n"
  "  vQ=aQ*reach; vR=vec4(iC.w,iN.w,0.0,0.0); vColor=iColor; vFill=iFill;\n"
  "  gl_Position=uProj*uView*vec4(iC.xyz+(u*aQ.x+w*aQ.y)*reach,1.0);\n"
  "}\n";

static const char gfx_ring_fs[] =
  GFX_GLSL
  "in vec2 vQ; flat in vec4 vR; flat in vec4 vColor; flat in vec4 vFill;\n"
  "out vec4 oColor;\n"
  "void main(){\n"
  "  float d=length(vQ); float px=max(fwidth(d),1e-6);\n"
  "  float e=abs(d-vR.x)/px;\n"
  "  float line=clamp(0.5*vR.y+0.5-e,0.0,1.0)*min(vR.y,1.0)*vColor.a;\n"
  "  float fill=clamp((vR.x-d)/px+0.5,0.0,1.0)*vFill.a*smoothstep(0.35,1.0,d/vR.x);\n"
  "  float a=line+fill*(1.0-line);\n"
  "  if(a<0.002) discard;\n"
  "  oColor=vec4(mix(vFill.rgb,vColor.rgb,line/a),a);\n"
  "}\n";

/* DUST: the lanes.  The vertices carry a colour and an intensity; a map
   of dust that trails round the axis breaks the intensity up, which is
   the difference between a galaxy's lane and a target.  The map is drawn
   once (DUST_MAP): worked out per frame, seven octaves under every pixel
   of several overlapping lanes cost more than all the rest of the scene. */
static const char gfx_dust_vs[] =
  GFX_GLSL
  "layout(location=0) in vec3 aPos;\n"
  "layout(location=1) in vec4 aColor;\n"
  "uniform mat4 uView; uniform mat4 uProj;\n"
  "out vec4 vColor; out vec3 vP;\n"
  "void main(){ vP=aPos; vColor=aColor;\n"
  "  gl_Position=uProj*uView*vec4(aPos,1.0); }\n";

/* Half the width of what the map covers, in disc radii. */
#define GFX_DUST_SPAN "1.15"
#define GFX_DUST_PX   1024

static const char gfx_dust_fs[] =
  GFX_GLSL
  "in vec4 vColor; in vec3 vP; uniform sampler2D texture0;\n"
  "uniform float uAxis; uniform float uScale; uniform float uAmount;\n"
  "out vec4 oColor;\n"
  "void main(){\n"
  "  vec2 p=(uAxis<0.5?vP.xy:vP.xz)*uScale;\n"
  "  float dust=texture(texture0,p/" GFX_DUST_SPAN "*0.5+0.5).r;\n"
  "  float k=mix(1.0,0.30+1.25*dust,uAmount);\n"
  /* a soft edge needs more steps than 8 bits have: dither by half one */
  "  float n=fract(52.9829189*fract(dot(gl_FragCoord.xy,vec2(0.06711056,0.00583715))))-0.5;\n"
  "  oColor=vec4(max(vColor.rgb*vColor.a*k+n/255.0,0.0),1.0);\n"
  "}\n";

static const char gfx_dust_map_fs[] =
  GFX_GLSL GFX_NOISE
  "in vec2 vUv; out vec4 oColor;\n"
  "void main(){\n"
  "  vec2 p=(vUv*2.0-1.0)*" GFX_DUST_SPAN ";\n"
  "  float r=length(p), a=1.9*log(r+0.08);\n"
  "  vec2 q=mat2(cos(a),-sin(a),sin(a),cos(a))*p;\n"
  "  float f=fbm(vec3(q*4.2,1.7),4);\n"
  "  float g=fbm(vec3(q*11.0,6.1),4);\n"
  "  oColor=vec4(vec3(smoothstep(0.25,0.80,0.65*f+0.35*g)),1.0);\n"
  "}\n";

/* STAR: a point of a given size in pixels, whatever the zoom. */
static const char gfx_star_vs[] =
  GFX_GLSL
  "layout(location=0) in vec2 aQ;\n"
  "layout(location=1) in vec4 iPos;\n"    /* position, size in pixels */
  "layout(location=2) in vec4 iColor;\n"
  "layout(location=3) in vec2 iTw;\n"     /* twinkle phase and rate */
  "uniform mat4 uView; uniform mat4 uProj; uniform float uPx;\n"
  "uniform float uTime;\n"
  "out vec2 vQ; flat out vec4 vColor; flat out float vSize;\n"
  "void main(){\n"
  "  vec4 v=uView*vec4(iPos.xyz,1.0);\n"
  "  float dist=max(-v.z,0.001), s=iPos.w*3.0+1.0;\n"
  "  v.xy+=aQ*0.5*s*uPx*dist;\n"
  "  float tw=0.84+0.16*sin(uTime*iTw.y+iTw.x);\n"
  "  vQ=aQ*0.5*s; vColor=vec4(iColor.rgb,iColor.a*tw); vSize=iPos.w;\n"
  "  gl_Position=uProj*v;\n"
  "}\n";

static const char gfx_star_fs[] =
  GFX_GLSL
  "in vec2 vQ; flat in vec4 vColor; flat in float vSize;\n"
  "out vec4 oColor;\n"
  "void main(){\n"
  "  float d=length(vQ), s=0.42*vSize;\n"
  "  float core=exp(-d*d/(2.0*s*s));\n"
  "  float halo=0.16*exp(-d/(0.55*vSize+0.3));\n"
  "  vec3 c=mix(vColor.rgb,vec3(1.0),0.55*core);\n"
  "  oColor=vec4(c*(core+halo)*vColor.a,1.0);\n"
  "}\n";

/* SKY: the nebula, over the whole sphere of directions.  Drawn once into
   a texture -- MODE 0 the view's own rectangle, for a view that never
   turns, MODE 1 an equirectangular map that SKY_VIEW then looks up by
   the direction of each pixel, so the sky turns with the scene. */
static const char gfx_quad_vs[] =
  GFX_GLSL
  "layout(location=0) in vec2 aQ; out vec2 vUv;\n"
  "void main(){ vUv=aQ*0.5+0.5; gl_Position=vec4(aQ,0.0,1.0); }\n";

static const char gfx_sky_fs[] =
  GFX_GLSL GFX_NOISE
  "in vec2 vUv; out vec4 oColor;\n"
  "uniform float uMode; uniform float uAspect;\n"
  "uniform vec3 uTop; uniform vec3 uBottom; uniform float uAmount;\n"
  "void main(){\n"
  "  vec3 d; float up;\n"
  "  if(uMode>0.5){\n"
  "    float lon=(vUv.x*2.0-1.0)*3.14159265, lat=(vUv.y-0.5)*3.14159265;\n"
  "    d=vec3(cos(lat)*sin(lon),sin(lat),-cos(lat)*cos(lon));\n"
  "    up=smoothstep(-0.85,0.65,d.y);\n"
  "  }else{\n"
  "    d=normalize(vec3((vUv-0.5)*vec2(uAspect,1.0)*1.15,-1.0));\n"
  "    up=1.0-vUv.y;\n"
  "  }\n"
  "  vec3 c=mix(uBottom,uTop*0.42,up*up);\n"
  "  if(uAmount>0.0){\n"
  "    vec3 p=d*2.1+vec3(3.1,0.0,1.7);\n"
  "    vec3 w=vec3(fbm(p,5),fbm(p+vec3(5.2,1.3,2.8),5),fbm(p+vec3(1.7,9.2,4.1),5))-0.5;\n"
  "    float f=fbm(p+w*2.6,7);\n"
  "    float g=fbm(p*1.7+w*3.8+11.0,7);\n"
  "    float ridge=1.0-abs(2.0*fbm(p*2.3+w*2.0+23.0,6)-1.0);\n"
  "    float cloud=smoothstep(0.42,0.80,f);\n"
  "    float glow=smoothstep(0.50,0.86,g);\n"
  "    float lane=smoothstep(0.80,0.98,ridge);\n"
  /* a second hue beside the given one, so the cloud has temperature */
  "    vec3 warm=uTop.brg*vec3(0.95,0.62,0.95);\n"
  "    c+=uTop*0.46*cloud*cloud+warm*0.24*glow*(0.35+cloud);\n"
  "    c+=uTop*0.10*pow(max(f,0.0),1.5);\n"
  "    c*=1.0-0.55*lane*(0.4+0.6*cloud);\n"
  "  }\n"
  /* the stars too far away to move: at most one to a cell, most of them
     barely there.  Not on the sphere, whose texels are several pixels
     wide on screen: a star there is a smudge. */
  "  if(uAmount>0.0&&uMode<0.5){\n"
  "    vec2 g=gl_FragCoord.xy/13.0; ivec2 k=ivec2(floor(g));\n"
  "    float m=hash(ivec3(k,41));\n"
  "    vec2 o=vec2(hash(ivec3(k,42)),hash(ivec3(k,43)))*0.84+0.08;\n"
  "    float e=length((fract(g)-o)*13.0);\n"
  "    if(hash(ivec3(k,44))<0.24)\n"
  "      c+=mix(vec3(0.75,0.83,1.0),vec3(1.0,0.93,0.84),hash(ivec3(k,45)))\n"
  "         *(0.05+0.45*m*m*m*m*m)*exp(-e*e*1.2);\n"
  "  }\n"
  "  c+=(hash(ivec3(gl_FragCoord.xy,7))-0.5)/255.0;\n"
  "  oColor=vec4(clamp(c,0.0,1.0),1.0);\n"
  "}\n";

static const char gfx_sky_view_fs[] =
  GFX_GLSL
  "in vec2 vUv; out vec4 oColor; uniform sampler2D texture0;\n"
  "uniform vec3 uRight; uniform vec3 uUp; uniform vec3 uFwd;\n"
  "uniform float uAspect; uniform float uScale;\n"
  "void main(){\n"
  "  vec2 q=vUv*2.0-1.0;\n"
  "  vec3 d=normalize(uFwd+uRight*q.x*uScale*uAspect+uUp*q.y*uScale);\n"
  "  vec2 uv=vec2(atan(d.x,-d.z)/6.2831853+0.5,asin(clamp(d.y,-1.0,1.0))/3.14159265+0.5);\n"
  /* level 0: the wrap at the back of the sky has an infinite derivative */
  "  oColor=vec4(textureLod(texture0,uv,0.0).rgb,1.0);\n"
  "}\n";

static GfxProgram *
gfx_program (GfxProgramId which)
{
  static const struct { const char *vs, *fs; } src[GFX_N_PROGRAMS] = {
    { gfx_orb_vs,  gfx_orb_fs },
    { gfx_link_vs, gfx_link_fs },
    { gfx_ring_vs, gfx_ring_fs },
    { gfx_dust_vs, gfx_dust_fs },
    { gfx_quad_vs, gfx_dust_map_fs },
    { gfx_star_vs, gfx_star_fs },
    { gfx_quad_vs, gfx_sky_fs },
    { gfx_quad_vs, gfx_sky_view_fs }
  };
  GfxProgram *p = &gfx_programs[which];
  int i;

  if (p->tried) return p->id ? p : NULL;
  p->tried = TRUE;
  if (rlGetVersion () < RL_OPENGL_33 || rlGetVersion () >= RL_OPENGL_ES_20)
    return NULL;
  p->id = rlLoadShaderProgram (src[which].vs, src[which].fs);
  /* raylib hands back its default program when one does not compile. */
  if (p->id == rlGetShaderIdDefault ()) p->id = 0;
  if (p->id == 0)
    {
      g_warning ("cmacs-libregnum: view program %d did not build",
                 (int) which);
      return NULL;
    }
  for (i = 0; i < GFX_N_UNIFORMS; i++)
    p->loc[i] = rlGetLocationUniform (p->id, gfx_uniform_names[i]);
  return p;
}

static void
gfx_set1 (GfxProgram *p, GfxUniform u, double v)
{
  float f = (float) v;
  if (p->loc[u] >= 0)
    rlSetUniform (p->loc[u], &f, RL_SHADER_UNIFORM_FLOAT, 1);
}

static void
gfx_set3 (GfxProgram *p, GfxUniform u, const float v[3])
{
  if (p->loc[u] >= 0)
    rlSetUniform (p->loc[u], v, RL_SHADER_UNIFORM_VEC3, 1);
}

/* What every scene pass needs to know about the camera of this frame. */
typedef struct
{
  Matrix view, proj;
  float  eye[3], right[3], up[3], fwd[3];
  float  px;               /* world units per pixel, one unit away */
  float  focal;            /* distance to what the camera looks at */
  float  tan_half, aspect;
} GfxCamera;

static void
gfx_camera_init (GfxCamera *c, Camera3D cam, int w, int h)
{
  float len;

  c->view = rlGetMatrixModelview ();
  c->proj = rlGetMatrixProjection ();
  c->eye[0] = cam.position.x;
  c->eye[1] = cam.position.y;
  c->eye[2] = cam.position.z;
  c->fwd[0] = cam.target.x - cam.position.x;
  c->fwd[1] = cam.target.y - cam.position.y;
  c->fwd[2] = cam.target.z - cam.position.z;
  c->focal = sqrtf (c->fwd[0] * c->fwd[0] + c->fwd[1] * c->fwd[1]
                    + c->fwd[2] * c->fwd[2]);
  len = (c->focal > 1e-6f) ? c->focal : 1.0f;
  c->fwd[0] /= len; c->fwd[1] /= len; c->fwd[2] /= len;
  /* The view matrix's rows are the camera's axes. */
  c->right[0] = c->view.m0; c->right[1] = c->view.m4;
  c->right[2] = c->view.m8;
  c->up[0] = c->view.m1; c->up[1] = c->view.m5; c->up[2] = c->view.m9;
  c->tan_half = tanf (cam.fovy * 0.5f * (float) (G_PI / 180.0));
  c->aspect = (h > 0) ? (float) w / (float) h : 1.0f;
  c->px = (h > 0) ? 2.0f * c->tan_half / (float) h : 0.001f;
}

static void
gfx_begin (GfxProgram *p, const GfxCamera *c)
{
  rlDrawRenderBatchActive ();
  rlEnableShader (p->id);
  if (!c) return;
  if (p->loc[GFX_U_VIEW] >= 0) rlSetUniformMatrix (p->loc[GFX_U_VIEW], c->view);
  if (p->loc[GFX_U_PROJ] >= 0) rlSetUniformMatrix (p->loc[GFX_U_PROJ], c->proj);
  gfx_set3 (p, GFX_U_EYE, c->eye);
  gfx_set1 (p, GFX_U_PX, c->px);
  gfx_set1 (p, GFX_U_FOCAL, c->focal);
}

static void
gfx_end (void)
{
  rlDisableVertexArray ();
  rlDisableVertexBuffer ();
  rlDisableShader ();
}

/* ── Instance buffers ────────────────────────────────────────────── */

/* One attribute of an instance: where it is and what it is made of. */
typedef struct
{
  int      size;           /* components */
  int      type;           /* RL_FLOAT or RL_UNSIGNED_BYTE */
  gboolean normalized;
  int      offset;
} GfxAttr;

/* A vertex array over a shared base mesh (location 0) and a growing
   buffer of instances (locations 1..). */
typedef struct
{
  guint vao, vbo;
  gsize capacity;          /* instances */
  guint base;              /* the base mesh the VAO was made over */
} GfxInstances;

static void
gfx_instances_free (GfxInstances *g)
{
  if (g->vbo) rlUnloadVertexBuffer (g->vbo);
  if (g->vao) rlUnloadVertexArray (g->vao);
  memset (g, 0, sizeof *g);
}

/* Put N instances of STRIDE bytes from DATA into G, over BASE. */
static gboolean
gfx_instances_upload (GfxInstances *g, guint base, int base_size,
                      const GfxAttr *attrs, int n_attrs,
                      const void *data, guint n, int stride)
{
  if (n == 0 || base == 0) return FALSE;
  if (g->vao == 0 || g->capacity < n || g->base != base)
    {
      gsize cap = MAX (64u, g->capacity);
      int i;

      while (cap < n) cap *= 2;
      if (cap * (gsize) stride > (gsize) G_MAXINT) return FALSE;
      gfx_instances_free (g);
      g->vao = rlLoadVertexArray ();
      if (g->vao == 0) return FALSE;
      rlEnableVertexArray (g->vao);
      rlEnableVertexBuffer (base);
      rlSetVertexAttribute (0, base_size, RL_FLOAT, false, 0, 0);
      rlEnableVertexAttribute (0);
      g->vbo = rlLoadVertexBuffer (NULL, (int) (cap * (gsize) stride), true);
      rlEnableVertexBuffer (g->vbo);
      for (i = 0; i < n_attrs; i++)
        {
          rlSetVertexAttribute ((guint) i + 1, attrs[i].size, attrs[i].type,
                                attrs[i].normalized, stride,
                                attrs[i].offset);
          rlEnableVertexAttribute ((guint) i + 1);
          rlSetVertexAttributeDivisor ((guint) i + 1, 1);
        }
      rlDisableVertexArray ();
      g->capacity = cap;
      g->base = base;
    }
  rlUpdateVertexBuffer (g->vbo, data, (int) n * stride, 0);
  return TRUE;
}

static void
gfx_instances_draw (GfxInstances *g, int vertices, guint n)
{
  if (!g->vao || n == 0) return;
  rlEnableVertexArray (g->vao);
  rlDrawVertexArrayInstanced (0, vertices, (int) n);
  rlDisableVertexArray ();
}

/* A base mesh: vertices in one static buffer. */
typedef struct { guint vbo; int count; } GfxMesh;

/* The unit square, two triangles, corners at +-1. */
static const GfxMesh *
gfx_quad (void)
{
  static GfxMesh m;
  static const float v[12] = { -1, -1,  1, -1,  1, 1,  -1, -1,  1, 1,  -1, 1 };

  if (!m.vbo)
    {
      m.vbo = rlLoadVertexBuffer (v, (int) sizeof v, false);
      m.count = 6;
    }
  return &m;
}

/* The unit ball of RINGS x SLICES cells, wound to face outward. */
static void
gfx_ball_make (GfxMesh *m, int rings, int slices)
{
  /* Counter-clockwise seen from outside, as raylib winds its own. */
  static const int DI[6] = { 0, 1, 1, 0, 1, 0 };
  static const int DJ[6] = { 0, 0, 1, 0, 1, 1 };
  int n = rings * slices * 6, i, j, k;
  float *v = g_new (float, (gsize) n * 3), *p = v;

  for (i = 0; i < rings; i++)
    for (j = 0; j < slices; j++)
      for (k = 0; k < 6; k++)
        {
          double lat = G_PI * (0.5 - (double) (i + DI[k]) / rings);
          double lon = 2.0 * G_PI * (double) (j + DJ[k]) / slices;
          *p++ = (float) (cos (lat) * sin (lon));
          *p++ = (float) sin (lat);
          *p++ = (float) (cos (lat) * cos (lon));
        }
  m->vbo = rlLoadVertexBuffer (v, (int) ((gsize) n * 3 * sizeof (float)),
                               false);
  m->count = n;
  g_free (v);
}

/* A hexagonal plate, tipped back so that its face shows both head-on and
   from the usual three-quarter view.  Outward faces counter-clockwise. */
static void
gfx_prism_make (GfxMesh *m)
{
  static const double HALF = 0.34, TIP = 38.0 * (G_PI / 180.0);
  float v[6 * 12 * 3];
  int i, k, o = 0;

  for (i = 0; i < 6; i++)
    {
      double a = i * G_PI / 3.0, b = (i + 1) * G_PI / 3.0;
      double c[12][3] = {
        { 0, 0, HALF }, { cos (a), sin (a), HALF }, { cos (b), sin (b), HALF },
        { 0, 0, -HALF }, { cos (b), sin (b), -HALF },
        { cos (a), sin (a), -HALF },
        { cos (a), sin (a), HALF }, { cos (a), sin (a), -HALF },
        { cos (b), sin (b), -HALF },
        { cos (a), sin (a), HALF }, { cos (b), sin (b), -HALF },
        { cos (b), sin (b), HALF }
      };
      for (k = 0; k < 12; k++)
        {
          v[o++] = (float) c[k][0];
          v[o++] = (float) (c[k][1] * cos (TIP) + c[k][2] * sin (TIP));
          v[o++] = (float) (c[k][2] * cos (TIP) - c[k][1] * sin (TIP));
        }
    }
  m->vbo = rlLoadVertexBuffer (v, (int) sizeof v, false);
  m->count = 6 * 12;
}

/* A cut stone: two four-sided points, the lower one longer. */
static void
gfx_gem_make (GfxMesh *m)
{
  float v[8 * 9];
  int i, k, o = 0;

  for (i = 0; i < 4; i++)
    {
      double a = i * G_PI / 2.0 + 0.35, b = a + G_PI / 2.0;
      double p[2][3] = { { sin (a), 0.22, cos (a) },
                         { sin (b), 0.22, cos (b) } };
      double c[6][3] = {
        { 0, 1.05, 0 }, { p[0][0], p[0][1], p[0][2] },
        { p[1][0], p[1][1], p[1][2] },
        { 0, -1.30, 0 }, { p[1][0], p[1][1], p[1][2] },
        { p[0][0], p[0][1], p[0][2] }
      };
      for (k = 0; k < 6; k++)
        {
          v[o++] = (float) c[k][0];
          v[o++] = (float) c[k][1];
          v[o++] = (float) c[k][2];
        }
    }
  m->vbo = rlLoadVertexBuffer (v, (int) sizeof v, false);
  m->count = 8 * 3;
}

#define GFX_LINK_SEGMENTS 16

/* The link strip: (t, side) for each corner. */
static const GfxMesh *
gfx_strip (void)
{
  static GfxMesh m;

  if (!m.vbo)
    {
      static const int DT[6] = { 0, 1, 1, 0, 1, 0 };
      static const int DS[6] = { -1, -1, 1, -1, 1, 1 };
      float v[GFX_LINK_SEGMENTS * 12];
      int i, k, o = 0;

      for (i = 0; i < GFX_LINK_SEGMENTS; i++)
        for (k = 0; k < 6; k++)
          {
            v[o++] = (float) (i + DT[k]) / (float) GFX_LINK_SEGMENTS;
            v[o++] = (float) DS[k];
          }
      m.vbo = rlLoadVertexBuffer (v, (int) sizeof v, false);
      m.count = GFX_LINK_SEGMENTS * 6;
    }
  return &m;
}

/* ── The instances themselves ────────────────────────────────────── */

typedef struct
{
  float  sphere[4];        /* centre, radius */
  guint8 color[4];
  guint8 mat[4];           /* self-light, landmark, faceted, seed */
} GfxOrb;

typedef struct
{
  float  a[4];             /* start, width in pixels */
  float  b[4];             /* end, style: 0 link, 1 guide */
  float  c[4];             /* control point, number of beads */
  guint8 ca[4], cb[4];
} GfxLink;

typedef struct
{
  float  c[4];             /* centre, radius */
  float  n[4];             /* normal, width in pixels */
  guint8 color[4], fill[4];
} GfxRing;

typedef struct
{
  float  pos[4];           /* position, size in pixels */
  guint8 color[4];
  float  twinkle[2];       /* phase, rate */
} GfxStar;

typedef struct
{
  float  pos[3];
  guint8 color[4];
} GfxDustVertex;

static const GfxAttr gfx_orb_attrs[] = {
  { 4, RL_FLOAT, FALSE, offsetof (GfxOrb, sphere) },
  { 4, RL_UNSIGNED_BYTE, TRUE, offsetof (GfxOrb, color) },
  { 4, RL_UNSIGNED_BYTE, TRUE, offsetof (GfxOrb, mat) }
};
static const GfxAttr gfx_link_attrs[] = {
  { 4, RL_FLOAT, FALSE, offsetof (GfxLink, a) },
  { 4, RL_FLOAT, FALSE, offsetof (GfxLink, b) },
  { 4, RL_FLOAT, FALSE, offsetof (GfxLink, c) },
  { 4, RL_UNSIGNED_BYTE, TRUE, offsetof (GfxLink, ca) },
  { 4, RL_UNSIGNED_BYTE, TRUE, offsetof (GfxLink, cb) }
};
static const GfxAttr gfx_ring_attrs[] = {
  { 4, RL_FLOAT, FALSE, offsetof (GfxRing, c) },
  { 4, RL_FLOAT, FALSE, offsetof (GfxRing, n) },
  { 4, RL_UNSIGNED_BYTE, TRUE, offsetof (GfxRing, color) },
  { 4, RL_UNSIGNED_BYTE, TRUE, offsetof (GfxRing, fill) }
};
static const GfxAttr gfx_star_attrs[] = {
  { 4, RL_FLOAT, FALSE, offsetof (GfxStar, pos) },
  { 4, RL_UNSIGNED_BYTE, TRUE, offsetof (GfxStar, color) },
  { 2, RL_FLOAT, FALSE, offsetof (GfxStar, twinkle) }
};

static void
gfx_rgba (guint32 rgba, guint8 out[4])
{
  out[0] = (guint8) ((rgba >> 24) & 0xFF);
  out[1] = (guint8) ((rgba >> 16) & 0xFF);
  out[2] = (guint8) ((rgba >>  8) & 0xFF);
  out[3] = (guint8) ( rgba        & 0xFF);
}

/* ── Drawing ─────────────────────────────────────────────────────── */

/* Draw N balls of mesh BALL lit from KEY, at NOW on the effect clock. */
static void
gfx_draw_orbs (GfxInstances *g, const GfxMesh *ball, const GfxCamera *cam,
               const float key[3], double now, const GfxOrb *orbs, guint n)
{
  GfxProgram *p = gfx_program (GFX_ORB);

  if (!p || n == 0) return;
  gfx_begin (p, cam);
  gfx_set3 (p, GFX_U_KEY, key);
  gfx_set1 (p, GFX_U_TIME, now);
  if (gfx_instances_upload (g, ball->vbo, 3, gfx_orb_attrs,
                            G_N_ELEMENTS (gfx_orb_attrs), orbs, n,
                            (int) sizeof (GfxOrb)))
    gfx_instances_draw (g, ball->count, n);
  gfx_end ();
}

/* Translucent passes test depth and do not write it: a link goes behind
   the node in front of it and never cuts what is drawn after. */
static void
gfx_translucent_begin (int blend)
{
  rlDrawRenderBatchActive ();
  rlSetBlendMode (blend);
  rlDisableDepthMask ();
  rlDisableBackfaceCulling ();
}

static void
gfx_translucent_end (void)
{
  rlSetBlendMode (RL_BLEND_ALPHA);
  rlEnableBackfaceCulling ();
  rlEnableDepthMask ();
}

/* DIRTY says the instances changed since the last frame. */
static void
gfx_draw_links (GfxInstances *g, const GfxCamera *cam, const GfxLink *links,
                guint n, gboolean dirty, double phase)
{
  GfxProgram *p = gfx_program (GFX_LINK);
  const GfxMesh *strip;

  if (!p || n == 0) return;
  strip = gfx_strip ();
  gfx_translucent_begin (RL_BLEND_ALPHA);
  gfx_begin (p, cam);
  gfx_set1 (p, GFX_U_PHASE, phase);
  if ((!dirty && g->vao && g->capacity >= n)
      || gfx_instances_upload (g, strip->vbo, 2, gfx_link_attrs,
                               G_N_ELEMENTS (gfx_link_attrs), links, n,
                               (int) sizeof (GfxLink)))
    gfx_instances_draw (g, strip->count, n);
  gfx_end ();
  gfx_translucent_end ();
}

static void
gfx_draw_rings (GfxInstances *g, const GfxCamera *cam, const GfxRing *rings,
                guint n)
{
  GfxProgram *p = gfx_program (GFX_RING);
  const GfxMesh *quad = gfx_quad ();

  if (!p || n == 0) return;
  gfx_translucent_begin (RL_BLEND_ALPHA);
  gfx_begin (p, cam);
  if (gfx_instances_upload (g, quad->vbo, 2, gfx_ring_attrs,
                            G_N_ELEMENTS (gfx_ring_attrs), rings, n,
                            (int) sizeof (GfxRing)))
    gfx_instances_draw (g, quad->count, n);
  gfx_end ();
  gfx_translucent_end ();
}

static void
gfx_draw_stars (GfxInstances *g, const GfxCamera *cam, const GfxStar *stars,
                guint n, gboolean dirty, double now)
{
  GfxProgram *p = gfx_program (GFX_STAR);
  const GfxMesh *quad = gfx_quad ();

  if (!p || n == 0) return;
  gfx_translucent_begin (RL_BLEND_ADDITIVE);
  gfx_begin (p, cam);
  gfx_set1 (p, GFX_U_TIME, now);
  if ((!dirty && g->vao && g->capacity >= n)
      || gfx_instances_upload (g, quad->vbo, 2, gfx_star_attrs,
                               G_N_ELEMENTS (gfx_star_attrs), stars, n,
                               (int) sizeof (GfxStar)))
    gfx_instances_draw (g, quad->count, n);
  gfx_end ();
  gfx_translucent_end ();
}

/* A rectangle covering the target, for the programs that fill it. */
static void
gfx_cover (void)
{
  static guint vao;
  const GfxMesh *quad = gfx_quad ();

  if (!vao)
    {
      vao = rlLoadVertexArray ();
      rlEnableVertexArray (vao);
      rlEnableVertexBuffer (quad->vbo);
      rlSetVertexAttribute (0, 2, RL_FLOAT, false, 0, 0);
      rlEnableVertexAttribute (0);
    }
  rlEnableVertexArray (vao);
  rlDisableDepthTest ();
  rlDisableBackfaceCulling ();
  rlDisableColorBlend ();
  rlDrawVertexArray (0, quad->count);
  rlEnableColorBlend ();
  rlEnableBackfaceCulling ();
  rlDisableVertexArray ();
}

/* A new W x H texture for the caller to draw into, with T bound; its id is
   0 when it could not be made.  Must not be called inside a texture-mode
   bracket.  No depth attachment: at the sizes baked here it would be most
   of the memory, for a pass that draws one rectangle. */
static gboolean
gfx_bake_begin (RenderTexture2D *t, int w, int h)
{
  memset (t, 0, sizeof *t);
  t->id = rlLoadFramebuffer ();
  if (t->id == 0) return FALSE;
  rlEnableFramebuffer (t->id);
  t->texture.id = rlLoadTexture (NULL, w, h,
                                 PIXELFORMAT_UNCOMPRESSED_R8G8B8A8, 1);
  t->texture.width = w;
  t->texture.height = h;
  t->texture.format = PIXELFORMAT_UNCOMPRESSED_R8G8B8A8;
  t->texture.mipmaps = 1;
  rlFramebufferAttach (t->id, t->texture.id, RL_ATTACHMENT_COLOR_CHANNEL0,
                       RL_ATTACHMENT_TEXTURE2D, 0);
  if (!rlFramebufferComplete (t->id))
    {
      rlDisableFramebuffer ();
      rlUnloadFramebuffer (t->id);
      rlUnloadTexture (t->texture.id);
      t->texture.id = 0;
      return FALSE;
    }
  BeginTextureMode (*t);
  return TRUE;
}

static Texture2D
gfx_bake_end (RenderTexture2D *t)
{
  gfx_cover ();
  gfx_end ();
  EndTextureMode ();
  rlUnloadFramebuffer (t->id);
  SetTextureFilter (t->texture, TEXTURE_FILTER_BILINEAR);
  return t->texture;
}

/* Draw the sky into a new texture: the whole sphere when SPHERE, else
   what a view of that shape shows of it.  CLOUD 0 leaves the gradient
   alone. */
static Texture2D
gfx_bake_sky (int w, int h, gboolean sphere, const float top[3],
              const float bottom[3], double cloud)
{
  GfxProgram *p = gfx_program (GFX_SKY);
  RenderTexture2D t = { 0 };

  if (!p || !gfx_bake_begin (&t, w, h)) return t.texture;
  gfx_begin (p, NULL);
  gfx_set1 (p, GFX_U_MODE, sphere ? 1.0 : 0.0);
  gfx_set1 (p, GFX_U_ASPECT, (double) w / (double) MAX (1, h));
  gfx_set3 (p, GFX_U_TOP, top);
  gfx_set3 (p, GFX_U_BOTTOM, bottom);
  gfx_set1 (p, GFX_U_AMOUNT, cloud);
  return gfx_bake_end (&t);
}

/* The dust map, made on first use when MAKE.  Only before the frame's
   target is bound: a bake ends with the window's own framebuffer bound,
   and the rest of the frame would go there. */
static guint
gfx_dust_map (gboolean make)
{
  static guint tex;
  GfxProgram *p;
  RenderTexture2D t;

  if (tex || !make) return tex;
  p = gfx_program (GFX_DUST_MAP);
  if (!p || !gfx_bake_begin (&t, GFX_DUST_PX, GFX_DUST_PX)) return 0;
  gfx_begin (p, NULL);
  tex = gfx_bake_end (&t).id;
  return tex;
}

/* The lanes are one triangle list rather than instances. */
typedef struct
{
  guint vao, vbo;
  gsize capacity;          /* vertices */
  guint count;
  float axis, scale;
} GfxDust;

static void
gfx_dust_free (GfxDust *d)
{
  if (d->vbo) rlUnloadVertexBuffer (d->vbo);
  if (d->vao) rlUnloadVertexArray (d->vao);
  memset (d, 0, sizeof *d);
}

static void
gfx_dust_upload (GfxDust *d, const GfxDustVertex *v, guint n)
{
  float zmax = 0.0f, reach = 0.0f;
  guint i;

  if (n > d->capacity)
    {
      gfx_dust_free (d);
      d->vao = rlLoadVertexArray ();
      rlEnableVertexArray (d->vao);
      d->vbo = rlLoadVertexBuffer (v, (int) (n * sizeof *v), true);
      rlEnableVertexBuffer (d->vbo);
      rlSetVertexAttribute (0, 3, RL_FLOAT, false, (int) sizeof *v,
                            (int) offsetof (GfxDustVertex, pos));
      rlEnableVertexAttribute (0);
      rlSetVertexAttribute (1, 4, RL_UNSIGNED_BYTE, true, (int) sizeof *v,
                            (int) offsetof (GfxDustVertex, color));
      rlEnableVertexAttribute (1);
      rlDisableVertexArray ();
      d->capacity = n;
    }
  else if (n > 0)
    rlUpdateVertexBuffer (d->vbo, v, (int) (n * sizeof *v), 0);
  d->count = n;

  /* Which plane the disc lies in, and how large it is: the dust is
     drawn in the disc's own proportions, not in world units. */
  for (i = 0; i < n; i++)
    {
      float r = MAX (fabsf (v[i].pos[0]),
                     MAX (fabsf (v[i].pos[1]), fabsf (v[i].pos[2])));
      zmax = MAX (zmax, fabsf (v[i].pos[2]));
      reach = MAX (reach, r);
    }
  d->axis = (zmax > 1e-4f) ? 1.0f : 0.0f;
  d->scale = (reach > 1e-4f) ? 1.0f / reach : 1.0f;
}

static void
gfx_draw_dust (GfxDust *d, const GfxCamera *cam, guint map)
{
  GfxProgram *p = gfx_program (GFX_DUST);

  if (!p || !map || !d->vao || d->count == 0) return;
  gfx_translucent_begin (RL_BLEND_ADDITIVE);
  gfx_begin (p, cam);
  gfx_set1 (p, GFX_U_AXIS, d->axis);
  gfx_set1 (p, GFX_U_SCALE, d->scale);
  gfx_set1 (p, GFX_U_AMOUNT, 1.0);
  rlActiveTextureSlot (0);
  rlEnableTexture (map);
  rlEnableVertexArray (d->vao);
  rlDrawVertexArray (0, (int) d->count);
  rlDisableTexture ();
  gfx_end ();
  gfx_translucent_end ();
}

/* Fill the target with the sphere of sky in TEX as the camera sees it. */
static void
gfx_draw_sky (guint tex, const GfxCamera *cam)
{
  GfxProgram *p = gfx_program (GFX_SKY_VIEW);

  if (!p || !tex) return;
  gfx_begin (p, NULL);
  gfx_set3 (p, GFX_U_RIGHT, cam->right);
  gfx_set3 (p, GFX_U_UP, cam->up);
  gfx_set3 (p, GFX_U_FWD, cam->fwd);
  gfx_set1 (p, GFX_U_ASPECT, cam->aspect);
  gfx_set1 (p, GFX_U_SCALE, cam->tan_half);
  rlActiveTextureSlot (0);
  rlEnableTexture (tex);
  gfx_cover ();
  rlDisableTexture ();
  gfx_end ();
  rlEnableDepthTest ();
}

#endif /* CMACS_LIBREGNUM_GFX_H */
