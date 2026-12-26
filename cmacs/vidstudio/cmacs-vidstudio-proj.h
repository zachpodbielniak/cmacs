/* cmacs-vidstudio-proj.h --- C-only video-project bridge API.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Plain-C wrapper around a libregnum Reel-based editor project (tracks of
 * clip segments joined by transitions, rendered with LrgReelRenderer and
 * exported via the ffmpeg-backed reel exporters).  Pulls in NO libregnum /
 * raylib types, so the DEFUN TU (which includes lisp.h and its `Color'
 * typedef) can include it freely -- the implementation is the only vidstudio
 * TU that includes <libregnum.h>. */

#ifndef CMACS_VIDSTUDIO_PROJ_H
#define CMACS_VIDSTUDIO_PROJ_H

#include <config.h>

#ifdef HAVE_CMACS_VIDSTUDIO

#include <glib.h>

typedef struct CmacsVidProject CmacsVidProject;

/* Transition kinds (cmacs_vidstudio_proj_set_transition `type'). */
enum
{
  CMACS_VID_TRANS_NONE = -1,
  CMACS_VID_TRANS_FADE = 0,
  CMACS_VID_TRANS_DISSOLVE,
  CMACS_VID_TRANS_WIPE,
  CMACS_VID_TRANS_SLIDE,
  CMACS_VID_TRANS_ZOOM,
  CMACS_VID_TRANS_IRIS,
  CMACS_VID_TRANS_FLIP,
  CMACS_VID_TRANS_PUSH,
  CMACS_VID_TRANS_CLOCK_WIPE
};

/* Effect kinds (cmacs_vidstudio_proj_add_effect `type'). */
enum
{
  CMACS_VID_FX_BLUR = 0,
  CMACS_VID_FX_BLOOM,
  CMACS_VID_FX_COLOR_GRADE,
  CMACS_VID_FX_VIGNETTE,
  CMACS_VID_FX_GRAIN
};

/* The largest frame a project may have, in pixels (16384 x 8192). */
#define CMACS_VIDSTUDIO_MAX_PIXELS ((gint64) 1 << 27)

/* Lifecycle. */
extern CmacsVidProject *cmacs_vidstudio_proj_new (int w, int h, double fps);
extern void cmacs_vidstudio_proj_free (CmacsVidProject *p);

extern int    cmacs_vidstudio_proj_width  (CmacsVidProject *p);
extern int    cmacs_vidstudio_proj_height (CmacsVidProject *p);
extern double cmacs_vidstudio_proj_fps    (CmacsVidProject *p);
extern int    cmacs_vidstudio_proj_total_frames (CmacsVidProject *p);

/* Tracks (z-order: 0 == bottom). */
extern guint cmacs_vidstudio_proj_add_track (CmacsVidProject *p);
extern guint cmacs_vidstudio_proj_n_tracks  (CmacsVidProject *p);
extern guint cmacs_vidstudio_proj_track_clip_count (CmacsVidProject *p,
                                                    guint track);
extern gint  cmacs_vidstudio_proj_track_total_frames (CmacsVidProject *p,
                                                      guint track);

/* Clip insertion -- each returns a stable clip id (>= 0), or -1 on error.
 * DURATION is in frames. */
extern gint cmacs_vidstudio_proj_add_solid_clip (CmacsVidProject *p,
                                                 guint track, int duration,
                                                 guint8 r, guint8 g, guint8 b,
                                                 guint8 a);
extern gint cmacs_vidstudio_proj_add_gradient_clip (CmacsVidProject *p,
                                                   guint track, int duration,
                                                   gboolean radial,
                                                   guint8 ar, guint8 ag,
                                                   guint8 ab, guint8 aa,
                                                   guint8 br, guint8 bg,
                                                   guint8 bb, guint8 ba);
extern gint cmacs_vidstudio_proj_add_shape_rect (CmacsVidProject *p,
                                                guint track, int duration,
                                                int x, int y, int w, int h,
                                                guint8 r, guint8 g, guint8 b,
                                                guint8 a);
extern gint cmacs_vidstudio_proj_add_shape_circle (CmacsVidProject *p,
                                                   guint track, int duration,
                                                   int cx, int cy, int radius,
                                                   guint8 r, guint8 g, guint8 b,
                                                   guint8 a);
extern gint cmacs_vidstudio_proj_add_caption (CmacsVidProject *p, guint track,
                                              int duration, const char *srt_path,
                                              int font_size, guint8 r, guint8 g,
                                              guint8 b, guint8 a,
                                              char **error_msg);
extern gint cmacs_vidstudio_proj_add_rich_text_clip (CmacsVidProject *p,
                                                    guint track,
                                                    const char *text,
                                                    int duration, int font_size,
                                                    int effect_type,
                                                    guint8 r, guint8 g, guint8 b,
                                                    guint8 a);
extern gint cmacs_vidstudio_proj_add_loop_clip (CmacsVidProject *p,
                                               guint track, const char *path,
                                               int duration, double loop_secs,
                                               char **error_msg);
extern gint cmacs_vidstudio_proj_add_freeze_clip (CmacsVidProject *p,
                                                  guint track, const char *path,
                                                  int duration,
                                                  double freeze_secs,
                                                  char **error_msg);
extern gint cmacs_vidstudio_proj_add_image_clip (CmacsVidProject *p,
                                                 guint track, const char *path,
                                                 int duration,
                                                 char **error_msg);
/* Add a video clip.  IN_SEC/OUT_SEC are the source in/out points in seconds:
   IN_SEC < 0 means start (0); OUT_SEC <= 0 (or past the source) means the whole
   video to its end.  The on-timeline duration is derived from the slice. */
extern gint cmacs_vidstudio_proj_add_video_clip (CmacsVidProject *p,
                                                 guint track, const char *path,
                                                 double in_sec, double out_sec,
                                                 char **error_msg);
extern gint cmacs_vidstudio_proj_add_text_clip (CmacsVidProject *p,
                                                guint track, const char *text,
                                                int duration,
                                                guint8 r, guint8 g, guint8 b,
                                                guint8 a);

/* Set the leading transition for CLIP_ID (applied between it and the previous
 * clip on the same track).  TYPE == CMACS_VID_TRANS_NONE removes it. */
extern gboolean cmacs_vidstudio_proj_set_transition (CmacsVidProject *p,
                                                     gint clip_id, int type,
                                                     int overlap_frames,
                                                     int easing);
/* Append an effect (CMACS_VID_FX_*) to CLIP_ID's effect chain. */
extern gboolean cmacs_vidstudio_proj_add_effect (CmacsVidProject *p,
                                                 gint clip_id, int type);
extern gboolean cmacs_vidstudio_proj_clear_effects (CmacsVidProject *p,
                                                    gint clip_id);

/* Editing. */
/* Resolve a whole-video clip's on-timeline length from its real (decoded)
   frame count -- fixes imports where ffprobe could not determine the duration
   (whole-video collapsed to a 1-frame placeholder).  Returns TRUE if changed. */
extern gboolean cmacs_vidstudio_proj_refresh_video_duration (CmacsVidProject *p,
                                                             gint clip_id);
extern gboolean cmacs_vidstudio_proj_refresh_all_video_durations
                                                       (CmacsVidProject *p);
extern gboolean cmacs_vidstudio_proj_set_clip_duration (CmacsVidProject *p,
                                                        gint clip_id,
                                                        int frames);
/* Split CLIP_ID at AT_FRAME (relative to the clip start); returns the new
 * clip id for the tail, or -1. */
extern gint cmacs_vidstudio_proj_split_clip (CmacsVidProject *p, gint clip_id,
                                             int at_frame);
extern gboolean cmacs_vidstudio_proj_move_clip (CmacsVidProject *p,
                                                gint clip_id, guint new_track,
                                                guint new_index);
/* Remove CLIP_ID.  RIPPLE TRUE shifts later clips earlier; FALSE leaves a
 * transparent gap of equal duration. */
extern gboolean cmacs_vidstudio_proj_remove_clip (CmacsVidProject *p,
                                                  gint clip_id,
                                                  gboolean ripple);

/* Per-clip query. */
extern gint cmacs_vidstudio_proj_clip_at (CmacsVidProject *p, guint track,
                                          guint index);
extern gint cmacs_vidstudio_proj_clip_duration (CmacsVidProject *p,
                                                gint clip_id);
extern gint cmacs_vidstudio_proj_clip_start_frame (CmacsVidProject *p,
                                                   gint clip_id);
/* TRUE once CLIP-ID's frames are decoded (video clips decode on a worker
   thread; the preview shows a placeholder until then).  Non-video clips
   and unknown ids are always TRUE. */
extern gboolean cmacs_vidstudio_proj_clip_ready (CmacsVidProject *p,
                                                 gint clip_id);

/* Preview: render FRAME and return PNG bytes (g_malloc'd; caller g_free's). */
extern guint8 *cmacs_vidstudio_proj_render_png (CmacsVidProject *p, int frame,
                                                gsize *out_n);
/* Playback preview: render FRAME as binary PPM (P6), downscaled to MAX-W
   pixels wide when positive.  Uncompressed -- much faster than PNG. */
extern guint8 *cmacs_vidstudio_proj_render_ppm (CmacsVidProject *p, int frame,
                                                int max_w, gsize *out_n);
/* Read a composited pixel at FRAME (for tests).  FALSE if out of range. */
extern gboolean cmacs_vidstudio_proj_frame_pixel (CmacsVidProject *p, int frame,
                                                  int x, int y, guint8 *r,
                                                  guint8 *g, guint8 *b,
                                                  guint8 *a);

/* Export (synchronous).  CODEC: 0 h264, 1 vp9, 2 h265, 3 prores, 4 av1.
   On success *ENCODER_OUT (if non-NULL) is the ffmpeg encoder that ran
   (g_malloc'd, may be NULL).  ffmpeg without an encoder for CODEC fails
   with a message saying so. */
extern gboolean cmacs_vidstudio_proj_export_video (CmacsVidProject *p,
                                                   const char *path, int codec,
                                                   char **encoder_out,
                                                   char **error_msg);
extern gboolean cmacs_vidstudio_proj_export_gif (CmacsVidProject *p,
                                                 const char *path,
                                                 char **error_msg);

/* Live viewport: render FRAME and return an owned GrlImage* (transfer full)
   as void* (raylib-free DEFUN layer).  Caller passes it to the render ctx. */
extern void *cmacs_vidstudio_proj_canvas_image (CmacsVidProject *p, int frame);

/* Per-clip transform / opacity / blend / effect params. */
extern gboolean cmacs_vidstudio_proj_set_opacity (CmacsVidProject *p,
                                                  gint clip_id, double o);
extern gboolean cmacs_vidstudio_proj_set_transform (CmacsVidProject *p,
                                                    gint clip_id, double x,
                                                    double y, double sx,
                                                    double sy, double rot);
extern gboolean cmacs_vidstudio_proj_set_clip_box (CmacsVidProject *p,
                                                   gint clip_id, int x, int y,
                                                   int w, int h);
extern gboolean cmacs_vidstudio_proj_set_clip_trim (CmacsVidProject *p,
                                                    gint clip_id, double in_sec,
                                                    double out_sec);
extern gboolean cmacs_vidstudio_proj_clip_slice (CmacsVidProject *p,
                                                 gint clip_id, double *in_sec,
                                                 double *out_sec,
                                                 double *src_dur);
extern gboolean cmacs_vidstudio_proj_set_anchor (CmacsVidProject *p,
                                                 gint clip_id, double ax,
                                                 double ay);
/* Blend mode == LrgReelBlendMode: 0 normal,1 multiply,2 screen,3 overlay,
   4 soft-light,5 add,6 color-dodge,7 color-burn. */
extern gboolean cmacs_vidstudio_proj_set_blend_mode (CmacsVidProject *p,
                                                     gint clip_id, int mode);
extern gboolean cmacs_vidstudio_proj_set_effect_param (CmacsVidProject *p,
                                                       gint clip_id,
                                                       int effect_index,
                                                       const char *prop,
                                                       double value);
/* Video-clip controls (no-op / FALSE on non-video clips). */
extern gboolean cmacs_vidstudio_proj_set_video_fit (CmacsVidProject *p,
                                                    gint clip_id, int fit);
extern gboolean cmacs_vidstudio_proj_set_video_rate (CmacsVidProject *p,
                                                     gint clip_id, double rate);
extern gboolean cmacs_vidstudio_proj_set_video_loop (CmacsVidProject *p,
                                                     gint clip_id,
                                                     gboolean loop);
/* Export quality (applied to the next video export). */
extern void cmacs_vidstudio_proj_set_export_quality (CmacsVidProject *p,
                                                     int crf, int bitrate_kbps);
/* Encoder threads for the next video export (libvpx-vp9 uses them; other
   encoders thread themselves).  0 = the CPU count, capped at 16. */
extern void cmacs_vidstudio_proj_set_export_threads (CmacsVidProject *p,
                                                     int threads);
extern void cmacs_vidstudio_proj_export_quality (CmacsVidProject *p, int *crf,
                                                 int *bitrate_kbps);
extern int cmacs_vidstudio_proj_export_threads (CmacsVidProject *p);
/* Render one FRAME straight to PATH (PNG/JPG by extension). */
extern gboolean cmacs_vidstudio_proj_export_still (CmacsVidProject *p,
                                                   int frame, const char *path,
                                                   char **error_msg);

/* ── Audio lane ─────────────────────────────────────────────────────────── */
extern gint cmacs_vidstudio_proj_add_audio_file (CmacsVidProject *p,
                                                 const char *path,
                                                 int from_frame, double volume,
                                                 double trim_start,
                                                 double trim_end,
                                                 char **error_msg);
/* Extract CLIP_ID's audio (video clip) and add it to the lane. */
extern gint cmacs_vidstudio_proj_add_audio_from_clip (CmacsVidProject *p,
                                                      gint clip_id,
                                                      int from_frame,
                                                      double volume,
                                                      char **error_msg);
extern gint cmacs_vidstudio_proj_add_audio_extract_file (CmacsVidProject *p,
                                                        const char *video_path,
                                                        int from_frame,
                                                        double volume,
                                                        char **error_msg);
extern gboolean cmacs_vidstudio_proj_set_audio_volume (CmacsVidProject *p,
                                                       gint id, double v);
extern gboolean cmacs_vidstudio_proj_set_audio_fade (CmacsVidProject *p,
                                                     gint id, double fade_in,
                                                     double fade_out);
extern gboolean cmacs_vidstudio_proj_remove_audio (CmacsVidProject *p, gint id);
extern guint cmacs_vidstudio_proj_audio_count (CmacsVidProject *p);
extern gboolean cmacs_vidstudio_proj_audio_at (CmacsVidProject *p, guint index,
                                               guint *out_id, int *out_from,
                                               int *out_frames,
                                               gboolean *out_extract);
extern void cmacs_vidstudio_proj_set_export_preset (CmacsVidProject *p,
                                                    const char *preset);
/* FORMAT: 0 WAV, 1 MP3, 2 AAC, 3 FLAC. */
extern gboolean cmacs_vidstudio_proj_export_audio (CmacsVidProject *p,
                                                   const char *path, int format,
                                                   char **error_msg);

/* ── Keyframing ─────────────────────────────────────────────────────────
   PARAM: 0 opacity, 1 x, 2 y, 3 scale, 4 rotation, 5 effect-param (uses
   EFFECT_INDEX + PROP).  FRAME is clip-relative.  EASING is an LrgEasingType. */
extern gboolean cmacs_vidstudio_proj_add_keyframe (CmacsVidProject *p,
                                                   gint clip_id, int param,
                                                   int effect_index,
                                                   const char *prop,
                                                   double frame, double value,
                                                   int easing);
/* PARAM < 0 clears all keyframes on the clip. */
extern gboolean cmacs_vidstudio_proj_clear_keyframes (CmacsVidProject *p,
                                                      gint clip_id, int param);
extern gint cmacs_vidstudio_proj_keyframe_count (CmacsVidProject *p,
                                                 gint clip_id);

/* ── Skeleton2D clips (libregnum 0.14) ──────────────────────────────────
   A .rskel2d character playing ANIMATION (NULL / "" = setup pose).
   DURATION <= 0 means one pass of the animation. */
extern gint cmacs_vidstudio_proj_add_skeleton2d_clip (CmacsVidProject *p,
                                                      guint track,
                                                      const char *path,
                                                      const char *animation,
                                                      int duration,
                                                      char **error_msg);
/* ANIMATION NULL keeps it ("" = setup pose); SPEED <= 0 keeps it;
   LOOP < 0 keeps it. */
extern gboolean cmacs_vidstudio_proj_set_skeleton2d_playback
  (CmacsVidProject *p, gint clip_id, const char *animation, double speed,
   int loop);
/* Root at (X, Y) in frame pixels, uniform SCALE; FLIP_X < 0 keeps it. */
extern gboolean cmacs_vidstudio_proj_set_skeleton2d_placement
  (CmacsVidProject *p, gint clip_id, double x, double y, double scale,
   int flip_x);
/* Procedural layers.  SLOT NULL / "" removes the layer. */
extern gboolean cmacs_vidstudio_proj_set_skeleton2d_blink
  (CmacsVidProject *p, gint clip_id, const char *slot, double min_interval,
   double max_interval, double duration, guint32 seed);
extern gboolean cmacs_vidstudio_proj_set_skeleton2d_breathe
  (CmacsVidProject *p, gint clip_id, const char *slot, double period,
   double amount);
/* Lip sync the mouth SLOT from audio clip AUDIO_ID (loudness) and/or a
   PHONEME_FILE (.csv or YAML alignment).  With an audio clip the line is
   timed by where that clip sits; a file alone starts at clip second
   START.  Returns the viseme key count, 0 when switched off (no source),
   or -1 with *ERROR_MSG. */
extern gint cmacs_vidstudio_proj_set_skeleton2d_lip_sync
  (CmacsVidProject *p, gint clip_id, gint audio_id, const char *phoneme_file,
   const char *slot, double start, double threshold, double crossfade,
   char **error_msg);
/* A blend-shape weight key (clip seconds, weight 0..1). */
extern gboolean cmacs_vidstudio_proj_add_skeleton2d_shape_key
  (CmacsVidProject *p, gint clip_id, const char *slot, const char *shape,
   double time, double weight);
extern gboolean cmacs_vidstudio_proj_clear_skeleton2d_shape_keys
  (CmacsVidProject *p, gint clip_id);
/* Animation and slot names (g_strfreev) and bone count of a .rskel2d. */
extern gboolean cmacs_vidstudio_proj_skeleton2d_file_info
  (const char *path, char ***animations, char ***slots, guint *bones,
   char **error_msg);
extern gboolean cmacs_vidstudio_proj_skeleton2d_state
  (CmacsVidProject *p, gint clip_id, char **animation, double *speed,
   gboolean *loop, double *x, double *y, double *scale, gboolean *flip,
   guint *lip_keys, guint *proc_layers, guint *shape_keys);

/* Serialize the project to a versioned, Lisp-readable S-expression
   (g_malloc'd; caller g_free's).  Load is an Elisp replay of the add-* DEFUNs. */
extern char *cmacs_vidstudio_proj_serialize (CmacsVidProject *p);

#endif /* HAVE_CMACS_VIDSTUDIO */
#endif /* CMACS_VIDSTUDIO_PROJ_H */
