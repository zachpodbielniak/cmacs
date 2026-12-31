/* cmacs-audio-stream.c --- GStreamer audio capture and playback streams.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Pipeline shapes:
 *   CAPTURE:   pipewiresrc|pulsesrc ! audioconvert ! audioresample
 *              ! capsfilter(audio/x-raw,format=S16LE,channels=N,rate=R)
 *              [ ! level (when enabled) ]
 *              ! appsink (emit-signals=t, max-buffers=4, drop=true)
 *
 *   PLAYBACK-FILE: playbin uri=URI audio-sink=(autoaudiosink)
 *
 *   PLAYBACK-PCM:  appsrc(caps=audio/x-raw,S16LE,N,R) ! audioconvert
 *                  ! audioresample ! volume ! autoaudiosink
 *
 * GMainContext attachment is identical to cmacs-video:
 *   gst_bus_create_watch + g_source_attach (cmacs_glib_get_context()).
 * Never gst_bus_add_watch (default context).
 *
 * Per-stream Lisp_Objects (state callbacks, anchor markers, level
 * callbacks) live in a single staticpro'd hash table keyed by handle
 * so GC roots remain valid across teardown.
 */

#include <config.h>

#ifdef HAVE_CMACS_AUDIO

#include "cmacs-audio-stream.h"
#include "cmacs-audio-registry.h"

#include "lisp.h"
#include "buffer.h"
#include "frame.h"
#include "cmacs-glib-loop.h"
#include "cmacs-eval-dispatch.h"

#include <gst/gst.h>
#include <gst/app/gstappsink.h>
#include <gst/app/gstappsrc.h>
#include <gst/audio/audio.h>

#include <math.h>
#include <string.h>

/* --- Lisp state hash (staticpro'd) ------------------------------------ */

static Lisp_Object cmacs_audio__lisp_state;
static gboolean    cmacs_audio__lisp_state_init_done;
static Lisp_Object QCcallbacks, QCanchor_buffer, QCanchor_marker, QClevel_callbacks;

static void
cmacs_audio__lisp_state_ensure (void)
{
  if (cmacs_audio__lisp_state_init_done)
    return;
  cmacs_audio__lisp_state_init_done = true;
  cmacs_audio__lisp_state = CALLN (Fmake_hash_table, QCtest, Qeql);
  staticpro (&cmacs_audio__lisp_state);
}

static Lisp_Object
cmacs_audio__lisp_get (uint64_t handle)
{
  cmacs_audio__lisp_state_ensure ();
  Lisp_Object key = make_uint (handle);
  return Fgethash (key, cmacs_audio__lisp_state, Qnil);
}

static void
cmacs_audio__lisp_put (uint64_t handle, Lisp_Object plist)
{
  cmacs_audio__lisp_state_ensure ();
  Lisp_Object key = make_uint (handle);
  Fputhash (key, plist, cmacs_audio__lisp_state);
}

static void
cmacs_audio__lisp_remove (uint64_t handle)
{
  if (!cmacs_audio__lisp_state_init_done)
    return;
  Lisp_Object key = make_uint (handle);
  Fremhash (key, cmacs_audio__lisp_state);
}

/* --- Error log helpers ------------------------------------------------ */

#define ERROR_LOG_MAX 32
typedef struct {
  gint64  ts_us;
  guint32 domain;
  gint    code;
  gchar  *msg;        /* owned */
  gchar  *debug;      /* owned */
} CmacsAudioErr;

static void
cmacs_audio__error_log_push (CmacsAudioStream *s, guint32 domain,
                             gint code, const char *msg, const char *debug)
{
  if (!s->error_log)
    s->error_log = g_array_sized_new (FALSE, FALSE, sizeof (CmacsAudioErr),
                                      ERROR_LOG_MAX);
  if (s->error_log->len >= ERROR_LOG_MAX)
    {
      CmacsAudioErr *front = &g_array_index (s->error_log, CmacsAudioErr, 0);
      g_free (front->msg);
      g_free (front->debug);
      g_array_remove_index (s->error_log, 0);
    }
  CmacsAudioErr e = { g_get_monotonic_time (), domain, code,
                      g_strdup (msg ? msg : ""),
                      g_strdup (debug ? debug : "") };
  g_array_append_val (s->error_log, e);
}

static void
cmacs_audio__error_log_free (CmacsAudioStream *s)
{
  if (!s->error_log)
    return;
  for (guint i = 0; i < s->error_log->len; i++)
    {
      CmacsAudioErr *e = &g_array_index (s->error_log, CmacsAudioErr, i);
      g_free (e->msg);
      g_free (e->debug);
    }
  g_array_free (s->error_log, TRUE);
  s->error_log = NULL;
}

/* --- State transitions ------------------------------------------------ */

Lisp_Object
cmacs_audio_state_symbol (CmacsAudioState st)
{
  switch (st)
    {
    case CMACS_AUDIO_STATE_INITIALIZING: return intern ("initializing");
    case CMACS_AUDIO_STATE_READY:        return intern ("ready");
    case CMACS_AUDIO_STATE_PLAYING:      return intern ("playing");
    case CMACS_AUDIO_STATE_PAUSED:       return intern ("paused");
    case CMACS_AUDIO_STATE_EOS:          return intern ("eos");
    case CMACS_AUDIO_STATE_ERROR:        return intern ("error");
    case CMACS_AUDIO_STATE_CLOSED:       return intern ("closed");
    }
  return Qnil;
}

Lisp_Object
cmacs_audio_source_symbol (CmacsAudioSourceKind k)
{
  switch (k)
    {
    case CMACS_AUDIO_SOURCE_AUTO:         return intern ("auto");
    case CMACS_AUDIO_SOURCE_PIPEWIRE:     return intern ("pipewire");
    case CMACS_AUDIO_SOURCE_PULSE:        return intern ("pulse");
    case CMACS_AUDIO_SOURCE_AUDIOTESTSRC: return intern ("test");
    case CMACS_AUDIO_SOURCE_COREAUDIO:    return intern ("coreaudio");
    }
  return intern ("auto");
}

CmacsAudioSourceKind
cmacs_audio_source_from_symbol (Lisp_Object sym)
{
  if (NILP (sym) || EQ (sym, intern ("auto"))) return CMACS_AUDIO_SOURCE_AUTO;
  if (EQ (sym, intern ("pipewire")))           return CMACS_AUDIO_SOURCE_PIPEWIRE;
  if (EQ (sym, intern ("pulse")))              return CMACS_AUDIO_SOURCE_PULSE;
  if (EQ (sym, intern ("test")))               return CMACS_AUDIO_SOURCE_AUDIOTESTSRC;
  if (EQ (sym, intern ("coreaudio")))          return CMACS_AUDIO_SOURCE_COREAUDIO;
  return CMACS_AUDIO_SOURCE_AUTO;
}

static void
cmacs_audio__fire_state_handlers (CmacsAudioStream *s)
{
  if (!s) return;
  Lisp_Object plist = cmacs_audio__lisp_get (s->handle);
  if (NILP (plist)) return;
  Lisp_Object cbs = plist_get (plist, QCcallbacks);
  if (NILP (cbs)) return;
  Lisp_Object handle = make_uint (s->handle);
  Lisp_Object state  = cmacs_audio_state_symbol (s->state);
  for (Lisp_Object tail = cbs; CONSP (tail); tail = XCDR (tail))
    cmacs_dispatch_safe_call2 (XCAR (tail), handle, state);
}

void
cmacs_audio_notify_activity (void)
{
  Lisp_Object fn = intern ("cmacs-audio--mode-line-update");

  /* Autoloaded, so a capture opened by code that never loaded
     cmacs-audio.el shows the indicator too. */
  if (!NILP (Ffboundp (fn)))
    cmacs_dispatch_safe_callN (fn, 0, NULL);
}

/* Runs on the main thread with a copy of the handle, never the stream: an
   earlier callback may have closed it. */
static gboolean
cmacs_audio__state_idle (gpointer user)
{
  CmacsAudioStream *s = cmacs_audio_registry_lookup (*(uint64_t *) user);

  if (s)
    {
      if (s->state == CMACS_AUDIO_STATE_ERROR
          || s->state == CMACS_AUDIO_STATE_EOS)
        s->capturing = FALSE;
      cmacs_audio__fire_state_handlers (s);
      cmacs_audio_notify_activity ();
    }
  return G_SOURCE_REMOVE;
}

/* Runs the state handlers, usually before returning.  A handler may close
   the stream, so look S up again before touching it afterwards. */
static void
cmacs_audio__set_state (CmacsAudioStream *s, CmacsAudioState newst)
{
  uint64_t *handle;

  if (s->state == newst)
    return;
  s->state = newst;
  handle = g_new (uint64_t, 1);
  *handle = s->handle;
  g_main_context_invoke_full (cmacs_glib_get_context (), G_PRIORITY_DEFAULT,
                              cmacs_audio__state_idle, handle, g_free);
}

/* The first channel of ARR, a list of levels in a `level' message.  That
   element sends a GValueArray, which GLib deprecates and GStreamer still
   uses there; a GstValueArray is what its other elements send.  */
static gboolean
first_channel_level (const GValue *arr, double *db)
{
  const GValue *v = NULL;

  if (arr == NULL)
    return FALSE;
  if (GST_VALUE_HOLDS_ARRAY (arr))
    {
      if (gst_value_array_get_size (arr) > 0)
        v = gst_value_array_get_value (arr, 0);
    }
  else
    {
      G_GNUC_BEGIN_IGNORE_DEPRECATIONS
      if (G_VALUE_HOLDS (arr, G_TYPE_VALUE_ARRAY))
        {
          GValueArray *a = g_value_get_boxed (arr);

          if (a != NULL && a->n_values > 0)
            v = g_value_array_get_nth (a, 0);
        }
      G_GNUC_END_IGNORE_DEPRECATIONS
    }
  if (v == NULL || !G_VALUE_HOLDS_DOUBLE (v))
    return FALSE;
  *db = g_value_get_double (v);
  return TRUE;
}

/* --- Bus watch -------------------------------------------------------- */

static gboolean
cmacs_audio__on_bus_message (GstBus *bus, GstMessage *msg, gpointer user)
{
  (void) bus;
  CmacsAudioStream *s = user;
  if (!s || s->state == CMACS_AUDIO_STATE_CLOSED)
    return G_SOURCE_CONTINUE;

  switch (GST_MESSAGE_TYPE (msg))
    {
    case GST_MESSAGE_ERROR:
      {
        GError *err = NULL;
        gchar  *dbg = NULL;
        gst_message_parse_error (msg, &err, &dbg);
        cmacs_audio__error_log_push (s,
                                     err ? err->domain : 0,
                                     err ? err->code : 0,
                                     err ? err->message : "(no message)",
                                     dbg);
        cmacs_audio__set_state (s, CMACS_AUDIO_STATE_ERROR);
        if (err) g_error_free (err);
        g_free (dbg);
      }
      break;

    case GST_MESSAGE_EOS:
      {
        uint64_t handle = s->handle;
        cmacs_audio__set_state (s, CMACS_AUDIO_STATE_EOS);
        s = cmacs_audio_registry_lookup (handle);
      }
      if (s && s->loop_p)
        {
          gst_element_seek_simple (s->pipeline, GST_FORMAT_TIME,
                                   GST_SEEK_FLAG_FLUSH | GST_SEEK_FLAG_KEY_UNIT,
                                   0);
          gst_element_set_state (s->pipeline, GST_STATE_PLAYING);
        }
      break;

    case GST_MESSAGE_STATE_CHANGED:
      if (GST_MESSAGE_SRC (msg) == GST_OBJECT (s->pipeline))
        {
          GstState old, new_st, pend;
          gst_message_parse_state_changed (msg, &old, &new_st, &pend);
          switch (new_st)
            {
            case GST_STATE_PLAYING: cmacs_audio__set_state (s, CMACS_AUDIO_STATE_PLAYING); break;
            case GST_STATE_PAUSED:  cmacs_audio__set_state (s, CMACS_AUDIO_STATE_PAUSED);  break;
            case GST_STATE_READY:   cmacs_audio__set_state (s, CMACS_AUDIO_STATE_READY);   break;
            default: break;
            }
        }
      break;

    case GST_MESSAGE_ELEMENT:
      {
        const GstStructure *st = gst_message_get_structure (msg);
        if (st && gst_structure_has_name (st, "level"))
          {
            const GValue *rms_arr = gst_structure_get_value (st, "rms");
            const GValue *peak_arr = gst_structure_get_value (st, "peak");
            double rms_db, peak_db;
            if (first_channel_level (rms_arr, &rms_db)
                && first_channel_level (peak_arr, &peak_db))
              {
                s->last_rms_db  = rms_db;
                s->last_peak_db = peak_db;
                s->last_level_us = g_get_monotonic_time ();
                /* Fire level handlers on main thread. */
                Lisp_Object plist = cmacs_audio__lisp_get (s->handle);
                if (!NILP (plist))
                  {
                    Lisp_Object cbs = plist_get (plist, QClevel_callbacks);
                    if (!NILP (cbs))
                      {
                        Lisp_Object handle = make_uint (s->handle);
                        Lisp_Object peak   = make_float (s->last_peak_db);
                        Lisp_Object rms    = make_float (s->last_rms_db);
                        for (Lisp_Object tail = cbs; CONSP (tail); tail = XCDR (tail))
                          cmacs_dispatch_safe_call3 (XCAR (tail),
                                                     handle, peak, rms);
                      }
                  }
              }
          }
      }
      break;

    default:
      break;
    }
  return G_SOURCE_CONTINUE;
}

static gboolean
cmacs_audio__attach_bus_watch (CmacsAudioStream *s)
{
  s->bus = gst_pipeline_get_bus (GST_PIPELINE (s->pipeline));
  if (!s->bus) return FALSE;
  s->bus_watch = gst_bus_create_watch (s->bus);
  if (!s->bus_watch) return FALSE;
  g_source_set_callback (s->bus_watch,
                         G_SOURCE_FUNC (cmacs_audio__on_bus_message),
                         /* G_SOURCE_FUNC, not a plain cast: a bus watch
                            callback really is a GstBusFunc, and casting it
                            straight to GSourceFunc is a cast between
                            incompatible function types.  The macro routes
                            it through void(*)(void), which is the form
                            GLib defines for exactly this. */
                         s, NULL);
  g_source_attach (s->bus_watch, cmacs_glib_get_context ());
  g_source_unref (s->bus_watch);
  return TRUE;
}

/* --- Captured PCM blocks ---------------------------------------------- */

/* One stretch of captured PCM.  Frames [start, fill) are not drained yet. */
typedef struct {
  guint   start;
  guint   fill;
  int16_t pcm[];
} CmacsAudioBlock;

static void
cmacs_audio__block_free (gpointer block)
{
  g_free (block);
}

/* Append N frames at PCM, adding blocks as they fill.  Call with frame_mtx
   held.  On allocation failure the rest of PCM is lost, but what was
   recorded before it is not. */
static void
cmacs_audio__append_pcm_locked (CmacsAudioStream *s, const int16_t *pcm,
                                gsize n)
{
  while (n > 0)
    {
      CmacsAudioBlock *b = g_queue_peek_tail (&s->pcm_blocks);
      gsize take;

      if (!b || b->fill == s->block_frames)
        {
          b = g_try_malloc (sizeof *b + ((gsize) s->block_frames * s->channels
                                         * sizeof (int16_t)));
          if (!b) return;
          b->start = b->fill = 0;
          g_queue_push_tail (&s->pcm_blocks, b);
        }
      take = MIN (n, (gsize) (s->block_frames - b->fill));
      memcpy (b->pcm + (gsize) b->fill * s->channels, pcm,
              take * s->channels * sizeof (int16_t));
      b->fill += take;
      s->pcm_frames += take;
      s->frames_processed += take;
      pcm += take * s->channels;
      n -= take;
    }
}

/* --- Appsink new-sample (CAPTURE) ------------------------------------- */

static GstFlowReturn
cmacs_audio__on_new_sample (GstAppSink *sink, gpointer user)
{
  CmacsAudioStream *s = user;
  GstSample *sample = gst_app_sink_pull_sample (sink);
  if (!sample) return GST_FLOW_EOS;
  GstBuffer *buf = gst_sample_get_buffer (sample);
  if (!buf) { gst_sample_unref (sample); return GST_FLOW_OK; }
  GstMapInfo info;
  if (!gst_buffer_map (buf, &info, GST_MAP_READ))
    { gst_sample_unref (sample); return GST_FLOW_ERROR; }

  guint sample_bytes = sizeof (int16_t) * s->channels;
  guint n_frames = info.size / sample_bytes;

  g_mutex_lock (&s->frame_mtx);
  cmacs_audio__append_pcm_locked (s, (const int16_t *) info.data, n_frames);
  s->last_sample_us = g_get_monotonic_time ();
  s->waveform_dirty = TRUE;
  g_mutex_unlock (&s->frame_mtx);

  gst_buffer_unmap (buf, &info);
  gst_sample_unref (sample);
  return GST_FLOW_OK;
}

/* --- Pipeline construction (CAPTURE) ---------------------------------- */

static const char *
cmacs_audio__factory_for_kind (CmacsAudioSourceKind k)
{
  switch (k)
    {
    case CMACS_AUDIO_SOURCE_PIPEWIRE:     return "pipewiresrc";
    case CMACS_AUDIO_SOURCE_PULSE:        return "pulsesrc";
    case CMACS_AUDIO_SOURCE_AUDIOTESTSRC: return "audiotestsrc";
    case CMACS_AUDIO_SOURCE_COREAUDIO:    return "osxaudiosrc";
    default: break;
    }
  return NULL;
}

/* cmacs_audio__set_device:
 * @e: a capture source element.
 * @device: (nullable): the device hint.
 * @monitor: record what an output plays instead of an input.
 * @strict: @device or nothing.  PipeWire otherwise gives a stream whose
 *   target is missing the default device, which for a recording is the
 *   wrong room; with this it waits for the target.
 *
 * Point @e at @device using whichever property the element has.
 * pulsesrc and osxaudiosrc call it "device"; pipewiresrc has no
 * "device" at all -- it takes "target-object" (a node name or serial,
 * e.g. the "cmacs-echo-cancel-source" the voice loop's echo-cancel
 * helper defines), with the deprecated "path" before PipeWire 0.3.64.
 * Setting a property an element lacks only logs a GLib warning, which
 * is how a device hint used to be silently ignored under PipeWire.
 *
 * For a monitor @device names the output, with or without PulseAudio's
 * ".monitor" suffix, and NULL is the default output.  PulseAudio has a
 * source of that name for every sink.  PipeWire has none: a capture
 * stream asks for the sink itself with "stream.capture.sink", and with
 * no target it follows the default sink when that changes.
 *
 * Returns: FALSE when @monitor was asked for and @e cannot do it.  */
static gboolean
cmacs_audio__set_device (GstElement *e, const char *device, gboolean monitor,
                         gboolean strict)
{
  static const char *const props[] = { "target-object", "device", "path" };
  GObjectClass *klass;
  gboolean pipewire;
  g_autofree gchar *name = NULL;

  if (!e)
    return TRUE;
  klass = G_OBJECT_GET_CLASS (e);
  pipewire = g_object_class_find_property (klass, "target-object")
    || g_object_class_find_property (klass, "path");

  if (monitor)
    {
      if (device && *device)
        {
          name = g_strdup (device);
          if (g_str_has_suffix (name, ".monitor"))
            name[strlen (name) - strlen (".monitor")] = '\0';
        }
      if (pipewire)
        {
          if (!g_object_class_find_property (klass, "stream-properties"))
            return FALSE;
        }
      else if (g_strcmp0 (G_OBJECT_TYPE_NAME (e), "GstPulseSrc") == 0)
        {
          gchar *source = name ? g_strconcat (name, ".monitor", NULL)
                               : g_strdup ("@DEFAULT_MONITOR@");
          g_free (name);
          name = source;
        }
      else
        return FALSE;
      device = name;
    }
  strict = strict && device && *device;
  if (pipewire && (monitor || strict)
      && g_object_class_find_property (klass, "stream-properties"))
    {
      GstStructure *st = gst_structure_new_empty ("props");

      if (monitor)
        gst_structure_set (st, "stream.capture.sink", G_TYPE_STRING, "true",
                           NULL);
      if (strict)
        gst_structure_set (st, "node.dont-fallback", G_TYPE_STRING, "true",
                           NULL);
      g_object_set (e, "stream-properties", st, NULL);
      gst_structure_free (st);
    }

  if (!device || !*device)
    return TRUE;
  for (gsize i = 0; i < G_N_ELEMENTS (props); i++)
    if (g_object_class_find_property (klass, props[i]))
      {
        g_object_set (e, props[i], device, NULL);
        break;
      }
  return TRUE;
}

/* Buffers a capture negotiates with PipeWire; see its use. */
#define CMACS_AUDIO_PIPEWIRE_BUFFERS (16)

static GstElement *
cmacs_audio__make_capture_source (CmacsAudioSourceKind requested,
                                  const char *device, gboolean monitor,
                                  gboolean strict,
                                  CmacsAudioSourceKind *out_chosen)
{
  GstElement *e;

  /* AUTO: try pipewiresrc, fall back to pulsesrc. */
  if (requested == CMACS_AUDIO_SOURCE_AUTO)
    {
      e = gst_element_factory_make ("pipewiresrc", "cmacs-audio-src");
      if (e) { *out_chosen = CMACS_AUDIO_SOURCE_PIPEWIRE; }
      else   { e = gst_element_factory_make ("pulsesrc", "cmacs-audio-src");
               if (e) *out_chosen = CMACS_AUDIO_SOURCE_PULSE; }
    }
  else
    {
      const char *fac = cmacs_audio__factory_for_kind (requested);
      if (!fac) return NULL;
      e = gst_element_factory_make (fac, "cmacs-audio-src");
      if (e) *out_chosen = requested;
    }
  if (!e) return NULL;
  /* pipewiresrc asks for one buffer.  When another program makes the graph's
     cycle shorter (1024 frames to 256), one buffer is not back in time for
     the next cycle, and a quarter or more of the audio is lost without an
     error until the stream is opened again. */
  if (*out_chosen == CMACS_AUDIO_SOURCE_PIPEWIRE
      && g_object_class_find_property (G_OBJECT_GET_CLASS (e), "min-buffers"))
    g_object_set (e, "min-buffers", CMACS_AUDIO_PIPEWIRE_BUFFERS, NULL);
  if (requested == CMACS_AUDIO_SOURCE_AUDIOTESTSRC)
    /* Real-time, like the microphone it stands in for.  Otherwise it runs
       as fast as the CPU allows into a stream that keeps everything. */
    g_object_set (e, "is-live", TRUE, NULL);
  else if (!cmacs_audio__set_device (e, device, monitor, strict))
    {
      gst_object_unref (gst_object_ref_sink (e));
      return NULL;
    }
  return e;
}

CmacsAudioStream *
cmacs_audio_stream_new_capture (CmacsAudioSourceKind kind, const char *device,
                                gboolean monitor, gboolean strict,
                                int rate, int channels,
                                gboolean enable_level, GError **error)
{
  CmacsAudioStream *s = g_new0 (CmacsAudioStream, 1);
  s->mode = CMACS_AUDIO_MODE_CAPTURE;
  s->source_kind = kind;
  s->device = device ? g_strdup (device) : NULL;
  s->sample_rate = rate > 0 ? rate : 16000;
  s->channels = channels > 0 ? channels : 1;
  s->bit_depth = 16;
  s->level_meter_enabled = enable_level;
  s->volume = 1.0;
  s->state = CMACS_AUDIO_STATE_INITIALIZING;
  g_mutex_init (&s->frame_mtx);
  g_mutex_init (&s->cb_mtx);
  g_queue_init (&s->pcm_blocks);
  s->block_frames = s->sample_rate * 5;

  CmacsAudioSourceKind chosen = kind;
  GstElement *src = cmacs_audio__make_capture_source (kind, device, monitor,
                                                      strict, &chosen);
  if (!src)
    {
      g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_FAILED,
                   "cmacs-audio: no usable %s source factory (tried %s)",
                   monitor ? "output monitor" : "capture",
                   cmacs_audio__factory_for_kind (kind) ?: "auto");
      cmacs_audio_stream_destroy (s);
      return NULL;
    }
  s->source_kind = chosen;

  GstElement *convert    = gst_element_factory_make ("audioconvert",  NULL);
  GstElement *resample   = gst_element_factory_make ("audioresample", NULL);
  GstElement *capsfilter = gst_element_factory_make ("capsfilter",    NULL);
  GstElement *level      = enable_level
    ? gst_element_factory_make ("level", NULL) : NULL;
  GstElement *sink       = gst_element_factory_make ("appsink", "cmacs-audio-sink");

  if (!convert || !resample || !capsfilter || !sink
      || (enable_level && !level))
    {
      g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_MISSING_PLUGIN,
                   "cmacs-audio: required GStreamer elements missing "
                   "(audioconvert/audioresample/capsfilter/appsink/level)");
      g_clear_object (&src);
      g_clear_object (&convert);
      g_clear_object (&resample);
      g_clear_object (&capsfilter);
      g_clear_object (&level);
      g_clear_object (&sink);
      cmacs_audio_stream_destroy (s);
      return NULL;
    }

  GstCaps *caps = gst_caps_new_simple ("audio/x-raw",
                                       "format",   G_TYPE_STRING, "S16LE",
                                       "channels", G_TYPE_INT, s->channels,
                                       "rate",     G_TYPE_INT, s->sample_rate,
                                       "layout",   G_TYPE_STRING, "interleaved",
                                       NULL);
  g_object_set (capsfilter, "caps", caps, NULL);
  gst_caps_unref (caps);

  g_object_set (sink,
                "emit-signals", TRUE,
                "max-buffers",  (guint) 4,
                "drop",         TRUE,
                "sync",         FALSE,
                NULL);
  g_signal_connect (sink, "new-sample",
                    G_CALLBACK (cmacs_audio__on_new_sample), s);

  if (level)
    g_object_set (level,
                  "interval",         (guint64) 100000000 /* 100 ms */,
                  "post-messages",    TRUE,
                  NULL);

  s->pipeline = gst_pipeline_new ("cmacs-audio-capture");
  if (level)
    {
      gst_bin_add_many (GST_BIN (s->pipeline),
                        src, convert, resample, capsfilter, level, sink, NULL);
      if (!gst_element_link_many (src, convert, resample, capsfilter,
                                  level, sink, NULL))
        {
          g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_NEGOTIATION,
                       "cmacs-audio: capture pipeline link failed");
          cmacs_audio_stream_destroy (s);
          return NULL;
        }
      s->level_elem = level;
    }
  else
    {
      gst_bin_add_many (GST_BIN (s->pipeline),
                        src, convert, resample, capsfilter, sink, NULL);
      if (!gst_element_link_many (src, convert, resample, capsfilter,
                                  sink, NULL))
        {
          g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_NEGOTIATION,
                       "cmacs-audio: capture pipeline link failed");
          cmacs_audio_stream_destroy (s);
          return NULL;
        }
    }
  s->appsink = sink;

  if (!cmacs_audio__attach_bus_watch (s))
    {
      g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_FAILED,
                   "cmacs-audio: failed to attach bus watch");
      cmacs_audio_stream_destroy (s);
      return NULL;
    }

  cmacs_audio_registry_insert (s);
  s->state = CMACS_AUDIO_STATE_READY;
  return s;
}

/* --- PLAYBACK (file via playbin) -------------------------------------- */

CmacsAudioStream *
cmacs_audio_stream_new_playback_file (const char *uri, GError **error)
{
  if (!uri || !*uri)
    {
      g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_FAILED,
                   "cmacs-audio: playback requires a URI");
      return NULL;
    }
  CmacsAudioStream *s = g_new0 (CmacsAudioStream, 1);
  s->mode = CMACS_AUDIO_MODE_PLAYBACK;
  s->uri = g_strdup (uri);
  s->sample_rate = 0;     /* file-driven */
  s->channels = 0;        /* file-driven */
  s->volume = 1.0;
  s->state = CMACS_AUDIO_STATE_INITIALIZING;
  g_mutex_init (&s->frame_mtx);
  g_mutex_init (&s->cb_mtx);

  GstElement *playbin = gst_element_factory_make ("playbin3", "cmacs-audio-play");
  if (!playbin)
    playbin = gst_element_factory_make ("playbin", "cmacs-audio-play");
  if (!playbin)
    {
      g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_MISSING_PLUGIN,
                   "cmacs-audio: playbin3/playbin element not available");
      cmacs_audio_stream_destroy (s);
      return NULL;
    }
  /* Suppress video stream entirely (audio-only). */
  GstElement *vsink = gst_element_factory_make ("fakesink", "cmacs-audio-fakevideo");
  if (vsink)
    {
      g_object_set (vsink, "sync", FALSE, NULL);
      g_object_set (playbin, "video-sink", vsink, NULL);
    }
  g_object_set (playbin, "uri", uri, "volume", s->volume, NULL);

  s->pipeline = playbin;

  if (!cmacs_audio__attach_bus_watch (s))
    {
      g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_FAILED,
                   "cmacs-audio: failed to attach bus watch");
      cmacs_audio_stream_destroy (s);
      return NULL;
    }
  cmacs_audio_registry_insert (s);
  s->state = CMACS_AUDIO_STATE_READY;
  return s;
}

/* --- PLAYBACK (PCM via appsrc) ---------------------------------------- */

CmacsAudioStream *
cmacs_audio_stream_new_playback_pcm (int rate, int channels, GError **error)
{
  CmacsAudioStream *s = g_new0 (CmacsAudioStream, 1);
  s->mode = CMACS_AUDIO_MODE_PLAYBACK;
  s->sample_rate = rate > 0 ? rate : 22050;
  s->channels = channels > 0 ? channels : 1;
  s->bit_depth = 16;
  s->volume = 1.0;
  s->state = CMACS_AUDIO_STATE_INITIALIZING;
  g_mutex_init (&s->frame_mtx);
  g_mutex_init (&s->cb_mtx);

  GstElement *src      = gst_element_factory_make ("appsrc", "cmacs-audio-src");
  GstElement *convert  = gst_element_factory_make ("audioconvert", NULL);
  GstElement *resample = gst_element_factory_make ("audioresample", NULL);
  GstElement *vol      = gst_element_factory_make ("volume", NULL);
  GstElement *sink     = gst_element_factory_make ("autoaudiosink", NULL);

  if (!src || !convert || !resample || !vol || !sink)
    {
      g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_MISSING_PLUGIN,
                   "cmacs-audio: required playback elements missing");
      g_clear_object (&src);
      g_clear_object (&convert);
      g_clear_object (&resample);
      g_clear_object (&vol);
      g_clear_object (&sink);
      cmacs_audio_stream_destroy (s);
      return NULL;
    }
  GstCaps *caps = gst_caps_new_simple ("audio/x-raw",
                                       "format",   G_TYPE_STRING, "S16LE",
                                       "channels", G_TYPE_INT, s->channels,
                                       "rate",     G_TYPE_INT, s->sample_rate,
                                       "layout",   G_TYPE_STRING, "interleaved",
                                       NULL);
  g_object_set (src,
                "caps", caps,
                "format", GST_FORMAT_TIME,
                "is-live", FALSE,
                "do-timestamp", TRUE,
                NULL);
  gst_caps_unref (caps);
  g_object_set (vol, "volume", s->volume, NULL);

  s->pipeline = gst_pipeline_new ("cmacs-audio-playback-pcm");
  gst_bin_add_many (GST_BIN (s->pipeline), src, convert, resample, vol, sink, NULL);
  if (!gst_element_link_many (src, convert, resample, vol, sink, NULL))
    {
      g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_NEGOTIATION,
                   "cmacs-audio: playback-pcm pipeline link failed");
      cmacs_audio_stream_destroy (s);
      return NULL;
    }
  s->appsrc = src;
  s->volume_elem = vol;

  if (!cmacs_audio__attach_bus_watch (s))
    {
      g_set_error (error, GST_CORE_ERROR, GST_CORE_ERROR_FAILED,
                   "cmacs-audio: failed to attach bus watch");
      cmacs_audio_stream_destroy (s);
      return NULL;
    }
  cmacs_audio_registry_insert (s);
  s->state = CMACS_AUDIO_STATE_READY;
  return s;
}

/* --- Destroy (load-bearing order, mirrors cmacs-video) ---------------- */

void
cmacs_audio_stream_destroy (CmacsAudioStream *s)
{
  if (!s) return;
  s->state = CMACS_AUDIO_STATE_CLOSED;

  if (s->bus_watch)
    {
      g_source_destroy (s->bus_watch);
      s->bus_watch = NULL;
    }

  if (s->pipeline)
    {
      gst_element_set_state (s->pipeline, GST_STATE_NULL);
      /* Drain bus to release refs. */
      if (s->bus)
        {
          GstMessage *m;
          while ((m = gst_bus_pop (s->bus)))
            gst_message_unref (m);
        }
    }

  if (s->waveform_surface)
    {
      cairo_surface_destroy (s->waveform_surface);
      s->waveform_surface = NULL;
    }

  /* The pipeline is NULL, so the streaming thread is gone. */
  g_queue_clear_full (&s->pcm_blocks, cmacs_audio__block_free);

  if (s->bus)      { gst_object_unref (s->bus); s->bus = NULL; }
  if (s->pipeline) { gst_object_unref (s->pipeline); s->pipeline = NULL; }

  g_free (s->uri);
  g_free (s->device);
  cmacs_audio__error_log_free (s);
  g_mutex_clear (&s->frame_mtx);
  g_mutex_clear (&s->cb_mtx);

  cmacs_audio__lisp_remove (s->handle);
  g_free (s);
}

/* --- State control ---------------------------------------------------- */

void cmacs_audio_stream_start (CmacsAudioStream *s)
{
  if (!s || !s->pipeline) return;
  s->capturing
    = (gst_element_set_state (s->pipeline, GST_STATE_PLAYING)
       != GST_STATE_CHANGE_FAILURE
       && s->mode == CMACS_AUDIO_MODE_CAPTURE);
}
void cmacs_audio_stream_pause (CmacsAudioStream *s)
{
  if (!s || !s->pipeline) return;
  gst_element_set_state (s->pipeline, GST_STATE_PAUSED);
  s->capturing = FALSE;
}
void cmacs_audio_stream_stop  (CmacsAudioStream *s)
{
  if (!s || !s->pipeline) return;
  gst_element_set_state (s->pipeline, GST_STATE_READY);
  s->capturing = FALSE;
}

void
cmacs_audio_stream_seek_ns (CmacsAudioStream *s, gint64 pos_ns)
{
  if (!s || !s->pipeline) return;
  gst_element_seek_simple (s->pipeline, GST_FORMAT_TIME,
                           GST_SEEK_FLAG_FLUSH | GST_SEEK_FLAG_KEY_UNIT,
                           pos_ns);
}

gint64
cmacs_audio_stream_position_ns (CmacsAudioStream *s)
{
  gint64 pos = -1;
  if (s && s->pipeline)
    gst_element_query_position (s->pipeline, GST_FORMAT_TIME, &pos);
  return pos;
}

gint64
cmacs_audio_stream_duration_ns (CmacsAudioStream *s)
{
  gint64 dur = -1;
  if (s && s->pipeline)
    gst_element_query_duration (s->pipeline, GST_FORMAT_TIME, &dur);
  return dur;
}

void
cmacs_audio_stream_set_volume (CmacsAudioStream *s, double v)
{
  if (!s) return;
  if (v < 0.0) v = 0.0; if (v > 1.0) v = 1.0;
  s->volume = v;
  if (s->volume_elem)
    g_object_set (s->volume_elem, "volume", v, NULL);
  else if (s->pipeline && s->mode == CMACS_AUDIO_MODE_PLAYBACK)
    g_object_set (s->pipeline, "volume", v, NULL);
}

void
cmacs_audio_stream_set_mute (CmacsAudioStream *s, gboolean m)
{
  if (!s) return;
  s->muted = m;
  if (s->volume_elem)
    g_object_set (s->volume_elem, "mute", (gboolean) m, NULL);
  else if (s->pipeline && s->mode == CMACS_AUDIO_MODE_PLAYBACK)
    g_object_set (s->pipeline, "mute", (gboolean) m, NULL);
}

/* --- PCM drain / push ------------------------------------------------- */

gsize
cmacs_audio_stream_available_frames (CmacsAudioStream *s)
{
  gsize n;

  if (!s || s->mode != CMACS_AUDIO_MODE_CAPTURE) return 0;
  g_mutex_lock (&s->frame_mtx);
  n = s->pcm_frames;
  g_mutex_unlock (&s->frame_mtx);
  return n;
}

gsize
cmacs_audio_stream_drain_pcm (CmacsAudioStream *s, int16_t *out, gsize n_frames)
{
  gsize got = 0;

  if (!s || s->mode != CMACS_AUDIO_MODE_CAPTURE || !out) return 0;
  g_mutex_lock (&s->frame_mtx);
  while (got < n_frames)
    {
      CmacsAudioBlock *b = g_queue_peek_head (&s->pcm_blocks);
      gsize take;

      if (!b) break;
      take = MIN (n_frames - got, (gsize) (b->fill - b->start));
      memcpy (out + got * s->channels,
              b->pcm + (gsize) b->start * s->channels,
              take * s->channels * sizeof (int16_t));
      b->start += take;
      got += take;
      if (b->start == b->fill)
        cmacs_audio__block_free (g_queue_pop_head (&s->pcm_blocks));
    }
  s->pcm_frames -= got;
  g_mutex_unlock (&s->frame_mtx);
  return got;
}

gboolean
cmacs_audio_stream_push_pcm (CmacsAudioStream *s, const int16_t *in, guint n_frames)
{
  if (!s || !s->appsrc || !in || n_frames == 0) return FALSE;
  gsize bytes = (gsize) n_frames * s->channels * sizeof (int16_t);
  GstBuffer *buf = gst_buffer_new_allocate (NULL, bytes, NULL);
  if (!buf) return FALSE;
  GstMapInfo info;
  gst_buffer_map (buf, &info, GST_MAP_WRITE);
  memcpy (info.data, in, bytes);
  gst_buffer_unmap (buf, &info);
  GstFlowReturn ret = gst_app_src_push_buffer (GST_APP_SRC (s->appsrc), buf);
  return ret == GST_FLOW_OK;
}

/* --- WAV writer (minimal RIFF/PCM) ------------------------------------ */

static void
cmacs_audio__put_le (guint8 *p, guint32 v, int n)
{
  for (int i = 0; i < n; i++)
    p[i] = (v >> (8 * i)) & 0xff;
}

gboolean
cmacs_audio_stream_write_wav (CmacsAudioStream *s, const char *path, GError **err)
{
  if (!s || s->mode != CMACS_AUDIO_MODE_CAPTURE)
    {
      g_set_error (err, G_FILE_ERROR, G_FILE_ERROR_INVAL,
                   "cmacs-audio: write-wav only valid on capture streams");
      return FALSE;
    }

  /* Copy under the lock, write without it: the streaming thread must not
     wait for a disk.  */
  gsize frame_bytes = (gsize) s->channels * sizeof (int16_t);
  g_mutex_lock (&s->frame_mtx);
  gsize dsize = s->pcm_frames * frame_bytes;
  guint8 *copy = g_try_malloc (dsize > 0 ? dsize : 1);
  if (copy)
    {
      gsize at = 0;
      for (GList *l = s->pcm_blocks.head; l; l = l->next)
        {
          CmacsAudioBlock *b = l->data;
          gsize n = (gsize) (b->fill - b->start) * frame_bytes;
          memcpy (copy + at, b->pcm + (gsize) b->start * s->channels, n);
          at += n;
        }
    }
  g_mutex_unlock (&s->frame_mtx);
  if (!copy)
    {
      g_set_error (err, G_FILE_ERROR, G_FILE_ERROR_NOMEM,
                   "cmacs-audio: no memory to write %s", path);
      return FALSE;
    }
  /* RIFF sizes are 32-bit.  */
  if (dsize > G_MAXUINT32 - 36)
    {
      g_free (copy);
      g_set_error (err, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                   "cmacs-audio: the recording is too long for a WAV file");
      return FALSE;
    }

  guint8 hdr[44];
  memcpy (hdr, "RIFF", 4);
  cmacs_audio__put_le (hdr + 4, 36 + (guint32) dsize, 4);
  memcpy (hdr + 8, "WAVEfmt ", 8);
  cmacs_audio__put_le (hdr + 16, 16, 4);
  cmacs_audio__put_le (hdr + 20, 1, 2);                      /* PCM */
  cmacs_audio__put_le (hdr + 22, s->channels, 2);
  cmacs_audio__put_le (hdr + 24, s->sample_rate, 4);
  cmacs_audio__put_le (hdr + 28, s->sample_rate * frame_bytes, 4);
  cmacs_audio__put_le (hdr + 32, frame_bytes, 2);
  cmacs_audio__put_le (hdr + 34, 16, 2);
  memcpy (hdr + 36, "data", 4);
  cmacs_audio__put_le (hdr + 40, (guint32) dsize, 4);

  FILE *f = fopen (path, "wb");
  gboolean ok = f != NULL;
  int e = errno;
  if (f)
    {
      ok = (fwrite (hdr, 1, sizeof hdr, f) == sizeof hdr
            && fwrite (copy, 1, dsize, f) == dsize);
      e = errno;
      if (fclose (f) != 0 && ok)
        {
          ok = FALSE;
          e = errno;
        }
    }
  g_free (copy);
  if (!ok)
    g_set_error (err, G_FILE_ERROR, g_file_error_from_errno (e),
                 "cmacs-audio: write %s: %s", path, g_strerror (e));
  return ok;
}

/* --- Anchoring -------------------------------------------------------- */

void
cmacs_audio_stream_attach_buffer (CmacsAudioStream *s, Lisp_Object marker)
{
  if (!s || !MARKERP (marker)) return;
  s->standalone_frame = NULL;
  Lisp_Object buf = Fmarker_buffer (marker);
  Lisp_Object plist = cmacs_audio__lisp_get (s->handle);
  if (NILP (plist)) plist = Qnil;
  plist = plist_put (plist, QCanchor_buffer, buf);
  plist = plist_put (plist, QCanchor_marker, marker);
  cmacs_audio__lisp_put (s->handle, plist);
}

void
cmacs_audio_stream_attach_frame (CmacsAudioStream *s, struct frame *f,
                                 int x, int y, int w, int h)
{
  if (!s || !f) return;
  s->standalone_frame = f;
  s->standalone_x = x;  s->standalone_y = y;
  s->standalone_w = w;  s->standalone_h = h;
  cmacs_audio_registry_attach_frame (f, s);
}

void
cmacs_audio_stream_detach (CmacsAudioStream *s)
{
  if (!s) return;
  if (s->standalone_frame)
    {
      cmacs_audio_registry_detach_frame (s->standalone_frame, s);
      s->standalone_frame = NULL;
    }
  Lisp_Object plist = cmacs_audio__lisp_get (s->handle);
  if (!NILP (plist))
    {
      plist = plist_put (plist, QCanchor_buffer, Qnil);
      plist = plist_put (plist, QCanchor_marker, Qnil);
      cmacs_audio__lisp_put (s->handle, plist);
    }
}

Lisp_Object
cmacs_audio_stream_anchor_buffer (CmacsAudioStream *s)
{
  if (!s) return Qnil;
  Lisp_Object plist = cmacs_audio__lisp_get (s->handle);
  if (NILP (plist)) return Qnil;
  return plist_get (plist, QCanchor_buffer);
}

Lisp_Object
cmacs_audio_stream_anchor_marker (CmacsAudioStream *s)
{
  if (!s) return Qnil;
  Lisp_Object plist = cmacs_audio__lisp_get (s->handle);
  if (NILP (plist)) return Qnil;
  return plist_get (plist, QCanchor_marker);
}

/* --- Callback registration -------------------------------------------- */

static void
cmacs_audio__add_handler (CmacsAudioStream *s, Lisp_Object fn,
                          Lisp_Object kw)
{
  if (!s) return;
  Lisp_Object plist = cmacs_audio__lisp_get (s->handle);
  if (NILP (plist)) plist = Qnil;
  Lisp_Object cbs = plist_get (plist, kw);
  cbs = Fcons (fn, cbs);
  plist = plist_put (plist, kw, cbs);
  cmacs_audio__lisp_put (s->handle, plist);
}

static void
cmacs_audio__remove_handler (CmacsAudioStream *s, Lisp_Object fn,
                             Lisp_Object kw)
{
  if (!s) return;
  Lisp_Object plist = cmacs_audio__lisp_get (s->handle);
  if (NILP (plist)) return;
  Lisp_Object cbs = plist_get (plist, kw);
  cbs = Fdelq (fn, cbs);
  plist = plist_put (plist, kw, cbs);
  cmacs_audio__lisp_put (s->handle, plist);
}

void cmacs_audio_stream_add_state_handler    (CmacsAudioStream *s, Lisp_Object fn)
{ cmacs_audio__add_handler (s, fn, QCcallbacks); }
void cmacs_audio_stream_remove_state_handler (CmacsAudioStream *s, Lisp_Object fn)
{ cmacs_audio__remove_handler (s, fn, QCcallbacks); }
void cmacs_audio_stream_add_level_handler    (CmacsAudioStream *s, Lisp_Object fn)
{ cmacs_audio__add_handler (s, fn, QClevel_callbacks); }
void cmacs_audio_stream_remove_level_handler (CmacsAudioStream *s, Lisp_Object fn)
{ cmacs_audio__remove_handler (s, fn, QClevel_callbacks); }

/* --- Module-internal init for keyword symbols ------------------------- */

void cmacs_audio__stream_init_symbols (void);
void
cmacs_audio__stream_init_symbols (void)
{
  QCcallbacks       = intern (":callbacks");
  QCanchor_buffer   = intern (":anchor-buffer");
  QCanchor_marker   = intern (":anchor-marker");
  QClevel_callbacks = intern (":level-callbacks");
  staticpro (&QCcallbacks);
  staticpro (&QCanchor_buffer);
  staticpro (&QCanchor_marker);
  staticpro (&QClevel_callbacks);
}

#endif /* HAVE_CMACS_AUDIO */
