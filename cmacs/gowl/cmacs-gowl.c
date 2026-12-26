/* cmacs-gowl.c — Gowl Wayland compositor integration
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Links against libgowl.  Instantiates GowlCompositor and exposes
 * operations as DEFUNs — keybinds, rules, layout, monitor, focus,
 * tags, session, client state, hooks, and GObject accessors for
 * full runtime GI control.
 *
 * Phase 7b: full window manager control from C/GI — no elisp required.
 */

#include <config.h>

#ifdef HAVE_CMACS_GOWL

#include "lisp.h"
#include "xwidget.h"
#include <epaths.h>
#include "cmacs-gowl.h"
#include "cmacs-gowl-pointer.h"
#include "cmacs-gowl-pointer-history.h"
#include "cmacs-gowl-textfield.h"
#include "cmacs-gowl-bar-slots.h"
#include "cmacs-gobject.h"
#include "cmacs-glib-loop.h"
#include "cmacs-eval-dispatch.h"
#include "keyboard.h"
#include "coding.h"
#include "../dbus/cmacs-dbus-internal.h"
#include <gowl.h>
#include <unistd.h>
#include <linux/input-event-codes.h>
#include <wayland-server-core.h>
#include <wayland-client-core.h>
#include <wlr/backend.h>
#include <wlr/backend/wayland.h>
#include <wlr/types/wlr_output.h>
#include "keyboard-shortcuts-inhibit-v1-client.h"

#ifdef HAVE_PGTK
#include <gdk/gdk.h>
#ifdef GDK_WINDOWING_WAYLAND
#include <gdk/gdkwayland.h>
#endif
#include "pgtkterm.h"
#include "frame.h"
#include "window.h"
#endif

#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_keyboard.h>
#include <wlr/types/wlr_seat.h>
#include <xkbcommon/xkbcommon-keysyms.h>
#include <wlr/types/wlr_buffer.h>
#include <drm_fourcc.h>
#include <cairo.h>
#include <pthread.h>
#include <math.h>

/* Persistent compositor instance.
   NOT static — cmacs-eval-dispatch.c accesses this for gowl dispatch. */
GowlCompositor *cmacs_gowl_compositor = NULL;

GowlCompositor *
cmacs_gowl_get_compositor (void)
{
  return cmacs_gowl_compositor;
}

/* ── Keybind action name <-> value ────────────────────────────────────
 *
 * gowl registers GowlAction as a GEnum whose nicks are exactly the
 * names a config uses, so both directions come out of that one table
 * instead of a switch that has to be extended in lockstep with gowl.
 * Adding an action upstream now reaches every cmacs surface at once:
 * `gowl-add-keybind', the D-Bus/MCP dispatch, and the cheatsheet.  */

gboolean
cmacs_gowl_action_from_name (const gchar *name, gint *out_action)
{
  GEnumClass *klass;
  GEnumValue *val;
  g_autofree gchar *norm = NULL;

  if (name == NULL || out_action == NULL)
    return false;

  /* gowl's YAML parser normalises underscores to hyphens; do the same
     so a config and an Elisp call spell an action identically. */
  norm = g_strdup (name);
  g_strdelimit (norm, "_", '-');

  klass = (GEnumClass *) g_type_class_ref (GOWL_TYPE_ACTION);
  val = g_enum_get_value_by_nick (klass, norm);
  if (val != NULL)
    *out_action = val->value;
  g_type_class_unref (klass);

  return val != NULL;
}

const gchar *
cmacs_gowl_action_to_name (gint action)
{
  GEnumClass *klass;
  GEnumValue *val;
  const gchar *nick = NULL;

  /* g_type_class_ref keeps the class alive for the process (GLib caches
     enum classes), so the nick stays valid after the unref below. */
  klass = (GEnumClass *) g_type_class_ref (GOWL_TYPE_ACTION);
  val = g_enum_get_value (klass, action);
  if (val != NULL)
    nick = val->value_nick;
  g_type_class_unref (klass);

  return nick;
}

/* TRUE while something holds the keyboard that the compositor's own
   focus gate would refuse to take it from: a keyboard-interactive
   layer-shell surface -- a launcher such as wofi, an on-screen
   keyboard -- or an X11 override-redirect popup that asked for the
   keyboard -- Zoom's "Leave meeting" panel, a wine dialog.  Asking
   about the layer alone, which is what this did until 2026-09, left
   the popup grab unprotected: the panel lost the keyboard to the next
   command Emacs ran, and Qt read that as a dismissal.

   Every cmacs path that moves seat keyboard focus does so by calling
   wlr_seat_keyboard_notify_enter() directly rather than going through
   gowl_compositor_focus_client(): embedded clients are deliberately
   invisible to the compositor's focus stack, so the guards inside
   focus_client() do not apply.  That makes this check the ONLY thing
   standing between an embedded-focus move and a stolen launcher, and
   it must be consulted before every one of them.

   The failure it prevents: wofi maps, arrangelayers grants it the
   keyboard, and milliseconds later a focus-follows-mouse enter, a
   click, or `post-command-hook' -> `gowl-return-focus-to-embed' takes
   the keyboard straight back.  wofi stays drawn, on top, covering the
   whole output -- and completely deaf.  The user can neither type into
   it, nor dismiss it, nor see that anything else is responding.
   Reported by Ben Doty, 2026-08-08.

   The compositor derives this from live surface state (mapped,
   keyboard_interactive, layer), so it releases by itself the moment
   the launcher goes away -- it cannot wedge focus permanently.
   `test/cmacs/cmacs-gowl-tests.el' asserts that no
   wlr_seat_keyboard_notify_enter or _clear_focus call site in this
   file skips it.

   The session lock counts too, and outranks both grabs: gowl's own
   focus gate refuses on `locked || keyboard_is_grabbed', and while a
   lock client (gowl-lock) is up gowl hands every key to whatever
   surface the seat has focused.  A cmacs path that moved the keyboard
   then -- a hover over an xwidget, `gowl-embed-focus' from a timer,
   the minibuffer-exit pop -- sent the password typed next to an
   application, and a leave that cleared focus left the lock screen
   deaf.  Called with the gowl lock held, like every caller here.  */
static gboolean
cmacs_gowl_keyboard_is_grabbed (void)
{
  return cmacs_gowl_compositor != NULL
         && (gowl_compositor_is_locked (cmacs_gowl_compositor)
             || gowl_compositor_keyboard_is_grabbed (cmacs_gowl_compositor));
}

/* Shared-object globals that user-written C configs declare as
   `extern GowlCompositor *gowl_compositor;` / `extern GowlConfig
   *gowl_config;`.  Standalone gowl defines them in its main.c; when
   embedded in cmacs we must provide matching symbols so the
   `g_module_open()` of a compiled C config can resolve them against
   the running process.  Values are populated at `--gowl` init time
   in src/emacs.c right before the C config is loaded (if any). */
GowlCompositor *gowl_compositor = NULL;
GowlConfig     *gowl_config     = NULL;

/* Mutex guarding wlroots seat, scene graph, and wl_display client-
   queue state.  The dispatch thread holds it during
   wl_event_loop_dispatch(); GDK event handlers and DEFUNs acquire
   it before calling wlroots functions.

   Recursive so a DEFUN that mutates compositor state under the
   mutex can safely emit a GObject signal whose handlers in turn
   call back through another DEFUN (e.g. a workspace-switch DEFUN
   emits `workspace-switched', which fires the ext-workspace-v1
   bridge which also wants the mutex).  wlroots itself uses no
   locking, but wayland-server's per-resource post_event path
   assumes single-threaded access; a recursive mutex gives the
   same guarantee without requiring every signal handler to know
   whether it was invoked from the dispatch tick or a main-thread
   DEFUN.

   Wave 2 (GSource-on-cmacs_context) deleted this and lost gtk_init:
   GDK calls wl_display_roundtrip_queue() long before Emacs reaches
   wait_reading_process_output, so the GSource never fires and the
   roundtrip blocks forever.  The dispatch thread is load-bearing
   during compositor bootstrap even if the GLib-loop integration
   otherwise duplicates its job; keep it. */
static pthread_mutex_t cmacs_gowl_mutex;

static pthread_once_t cmacs_gowl_mutex_once = PTHREAD_ONCE_INIT;

static void
cmacs_gowl_mutex_init (void)
{
  pthread_mutexattr_t attr;

  pthread_mutexattr_init (&attr);
  pthread_mutexattr_settype (&attr, PTHREAD_MUTEX_RECURSIVE);
  pthread_mutex_init (&cmacs_gowl_mutex, &attr);
  pthread_mutexattr_destroy (&attr);
}

/* Idempotent accessor; callers use pthread_mutex_lock/unlock on
   &cmacs_gowl_mutex directly afterwards.  Called from
   cmacs_gowl_start_thread and from every DEFUN that locks. */
static inline void
cmacs_gowl_ensure_mutex (void)
{
  pthread_once (&cmacs_gowl_mutex_once, cmacs_gowl_mutex_init);
}

/* How deep the calling thread is in cmacs_gowl_lock, and whether it
   is the dispatch thread.  Per thread, so neither needs a lock.

   The depth is what lets the outermost unlock tell it is the last
   one, and what lets `gowl-stop' refuse to run with the lock held
   (it joins the dispatch thread, which would wait on that lock
   forever).  The dispatch thread's own loop locks the mutex directly
   and is not counted; callbacks it runs that take the lock again
   are.  */
static __thread int cmacs_gowl_lock_depth;
static __thread bool cmacs_gowl_on_dispatch_thread;

static void cmacs_gowl_wake_dispatch (void);

/* Public wrappers around the compositor dispatch mutex so other cmacs
   subsystems (e.g. cmacs-screensaver pushing raw frames into the scene
   graph) can serialise against the gowl dispatch thread, which mutates and
   renders the scene under this same (recursive) lock. */

void
cmacs_gowl_lock (void)
{
  cmacs_gowl_ensure_mutex ();
  pthread_mutex_lock (&cmacs_gowl_mutex);
  cmacs_gowl_lock_depth++;
}

/* Release the lock.  When this is the calling thread's outermost
   release and the thread is not the dispatch thread, wake the
   dispatch thread.

   That thread sleeps in poll() on the event loop's fd and on the wake
   eventfd, nothing else.  What a DEFUN does under the lock queues work
   that neither fd announces: events for clients (sent only when the
   dispatch thread next flushes), a frame scheduled through an idle
   source on the event loop (run only when it next dispatches).  So a
   `gowl-close-client', an injected click or a moved scene node took
   effect whenever some unrelated event next arrived -- an MCP
   `desktop_click' could wait seconds for its own click.  Waking it
   makes it flush and dispatch at once.

   Every outermost release wakes, read-only or not: telling them apart
   would mean annotating several hundred call sites, and a needless
   wake costs one eventfd write and one empty dispatch.  */
void
cmacs_gowl_unlock (void)
{
  bool outermost;

  cmacs_gowl_lock_depth--;
  outermost = cmacs_gowl_lock_depth <= 0;
  if (cmacs_gowl_lock_depth < 0)
    cmacs_gowl_lock_depth = 0;
  pthread_mutex_unlock (&cmacs_gowl_mutex);

  if (outermost && !cmacs_gowl_on_dispatch_thread)
    cmacs_gowl_wake_dispatch ();
}

/* The last-set wallpaper and the alpha module's two opacities, so that
   `gowl-wallpaper-info' and `gowl-alpha-info' can answer without poking
   into the modules' private structs.  Reset in
   cmacs_gowl_forget_compositor_state.  */
#define CMACS_GOWL_ALPHA_FOCUSED 1.0f
#define CMACS_GOWL_ALPHA_UNFOCUSED 0.8f
static gchar *cmacs_wallpaper_path;
static gchar *cmacs_wallpaper_mode;
static gfloat cmacs_alpha_focused = CMACS_GOWL_ALPHA_FOCUSED;
static gfloat cmacs_alpha_unfocused = CMACS_GOWL_ALPHA_UNFOCUSED;

/* Clipboard sync: signal handler ID (0 = not watching) */
static gulong cmacs_clipboard_handler_id = 0;
static gulong cmacs_psel_handler_id = 0;
/* What `gowl-clipboard-watch' was asked for.  The handler ids belong to
   one compositor and are dropped with it; these outlive it, so the
   watch comes back with the next `gowl-start' (and a watch asked for
   before gowl ran starts with it) -- see cmacs_gowl_clipboard_rearm.  */
static bool cmacs_clipboard_watch_wanted = false;
static bool cmacs_clipboard_watch_primary = false;
static void cmacs_gowl_clipboard_rearm (void);

/* ── Embed view (GTK widget inside Emacs frame) ────────────────────────
 *
 * Each embedded client gets a GtkDrawingArea added to the Emacs frame's
 * GtkFixed container.  The draw callback reads pixels from the client's
 * wlr_buffer via wlr_buffer_begin_data_ptr_access() (CPU-side, no EGL)
 * and paints them with Cairo.  A wl_listener on surface->events.commit
 * queues a redraw when the client renders a new frame.
 *
 * Input: mouse/keyboard events on the GtkDrawingArea are forwarded to
 * the Wayland client via the compositor's wlr_seat.
 */

struct gowl_embed_view
{
  GtkWidget *widget;            /* GtkDrawingArea in the Emacs frame, or
                                   NULL once the frame took it along; set
                                   through gowl_embed_view_set_widget */
  GowlClient *client;          /* The embedded Wayland client */
  struct frame *emacs_frame;   /* Emacs frame containing the widget */
  struct wl_listener commit;   /* wlr_surface commit listener */
  struct wl_listener destroy;  /* wlr_surface destroy listener */
  gboolean xwidget_managed;   /* TRUE if widget is owned by xwidget system */
  unsigned char *pixel_buf;    /* Pixel readback buffer */
  size_t pixel_buf_size;       /* Allocated size of pixel_buf */
  cairo_surface_t *cr_surface; /* Cairo surface wrapping pixel_buf */
  int tex_w, tex_h;            /* Last captured texture dimensions */
  int view_w, view_h;          /* Widget display size */
  gboolean dirty;              /* New frame available */
  guint idle_id;               /* Pending idle capture source, or 0 */
  /* The main-thread teardown scheduled by the surface's destroy
     listener, or 0.  Written on the dispatch thread under the gowl
     lock, read and cancelled under it by gowl_embed_view_free, so a
     view freed by a DEFUN or a killed xwidget before the idle runs
     never reaches the idle a second time.  */
  guint destroy_idle_id;
  /* The xwidget this view belongs to, when xwidget_managed, so the
     destroy idle can clear the xwidget's pointer to it.  Without
     this, a client that exited by itself left `xw->gowl_view'
     pointing at a freed view, and killing the buffer freed it
     again.  */
  struct xwidget *xw;
};

static GHashTable *embed_views = NULL; /* GowlClient* -> gowl_embed_view* */

/* Set VIEW's widget.  A weak pointer, because the view does not own it:
   the frame's GtkFixed destroys its children when the frame is deleted,
   and the view, which lives as long as the client, kept the freed widget
   and handed it to the next window that showed the buffer.  */
static void
gowl_embed_view_set_widget (struct gowl_embed_view *view, GtkWidget *widget)
{
  if (view->widget != NULL)
    g_object_remove_weak_pointer (G_OBJECT (view->widget),
                                  (gpointer *) &view->widget);
  view->widget = widget;
  if (widget != NULL)
    g_object_add_weak_pointer (G_OBJECT (widget),
                               (gpointer *) &view->widget);
}

/* The direct gowl-embed view that currently owns keyboard focus
   (click-to-focus model), or NULL.  Prevents xwidget focus-follows-mouse
   leave events from clearing compositor keyboard focus.  */
static struct gowl_embed_view *direct_embed_kb_owner;

/* ── Prefix-key focus redirect state ──────────────────────────────────
 *
 * Set by cmacs_gowl_key_intercept() when a prefix key is detected and
 * we push a focus redirect on the seat.  Cleared by the matching
 * `gowl-return-focus-to-embed` DEFUN (called from Elisp
 * post-command-hook).  Lives at file scope because push/pop happen
 * from different call sites: push is in the compositor dispatch
 * callback, pop comes from Elisp after the command chain completes.
 *
 * At most one redirect is active at a time — nested prefix sequences
 * short-circuit because we only push when the embed is focused, and
 * after a successful push Emacs holds focus.
 *
 * cmacs_gowl_redirect_is_sticky distinguishes two redirect modes:
 *   - prefix-key (C-x etc): Emacs's post-command-hook pops after the
 *     command completes.  Auto-pop.
 *   - sticky (plain ESC, hardcoded): Emacs keeps focus until the
 *     user explicitly returns (click on embed, or calls
 *     `gowl-return-focus-to-embed').  No auto-pop. */
static GowlFocusToken *cmacs_gowl_active_focus_token = NULL;
static gboolean        cmacs_gowl_redirect_is_sticky  = FALSE;

/* The compositor cmacs_gowl_connect_dbus_signals last connected its
   handlers to, or NULL.  File scope (not a static inside that
   function) so cmacs_gowl_forget_compositor_state can reset it.  */
static gpointer cmacs_gowl_signals_connected_for = NULL;

/* ── Pending embed counter (for client-map callback) ─────────────────
 * Incremented by gowl-embed-expect-client, decremented by the
 * client-map callback.  When > 0, newly mapped clients that weren't
 * caught by prefloat PID matching are force-embedded.
 *
 * Every expectation is used up by the NEXT embed, whichever path
 * caught it: `gowl-embed' asks for both a prefloat PID and an
 * expectation, and when the PID match took the window (every
 * non-sandboxed program) the counter used to stay armed -- the next
 * unrelated window to map (a dialog, a browser) was then claimed,
 * hidden and never shown by anybody.  And it expires at
 * cmacs_embed_pending_deadline (monotonic microseconds): a program
 * that never maps a window must not leave a trap for the next one.
 * Both read and written under the gowl lock: the map callback runs on
 * the dispatch thread.
 *
 * Each expectation remembers the PID it was armed for (0: none), and a
 * window the prefloat PID already embedded uses up only ITS OWN
 * program's expectation (or one armed for no PID).  Otherwise another
 * program prefloat'd for some other reason (an app buffer, a launcher)
 * that mapped first used up a flatpak's expectation, and the flatpak's
 * window then tiled on the desktop instead of embedding.  A window no
 * PID caught takes the expectation of its own PID, else one armed for
 * no PID, else the oldest -- the sandboxed program's window has
 * another PID than the one that was spawned, which is why the
 * expectation exists at all.  Oldest first; when full, the oldest is
 * dropped.  */
#define CMACS_EMBED_PENDING_MAX (32)
static pid_t cmacs_embed_pending_pids[CMACS_EMBED_PENDING_MAX];
static int cmacs_embed_pending_count = 0;
static gint64 cmacs_embed_pending_deadline = 0;

/* Index of the oldest expectation armed for PID, or -1.  */
static int
cmacs_embed_pending_find (pid_t pid)
{
  int i;

  for (i = 0; i < cmacs_embed_pending_count; i++)
    if (cmacs_embed_pending_pids[i] == pid)
      return i;
  return -1;
}

/* Use up expectation I, keeping the others in order.  */
static void
cmacs_embed_pending_remove (int i)
{
  if (i < 0 || i >= cmacs_embed_pending_count)
    return;
  memmove (&cmacs_embed_pending_pids[i], &cmacs_embed_pending_pids[i + 1],
           (size_t) (cmacs_embed_pending_count - i - 1) * sizeof (pid_t));
  cmacs_embed_pending_count--;
}

/* The expectation a newly mapped window of PID uses up: its own, else
   one armed for no PID, else (when ANY) the oldest; -1 for none.  */
static int
cmacs_embed_pending_match (pid_t pid, gboolean any)
{
  int i = pid > 0 ? cmacs_embed_pending_find (pid) : -1;

  if (i < 0)
    i = cmacs_embed_pending_find (0);
  if (i < 0 && any && cmacs_embed_pending_count > 0)
    i = 0;
  return i;
}

static void
gowl_embed_view_capture (struct gowl_embed_view *view)
{
  struct wlr_surface *surface;
  struct wlr_buffer *buffer;
  void *data;
  uint32_t fmt;
  size_t src_stride, needed;
  int tw, th;

  /* Access pixel data directly from the buffer -- no EGL needed, so
     the GTK main thread can do it.  Under the compositor's lock,
     though, for the whole of the read: `surface->buffer' is the
     buffer of the LAST commit, and the dispatch thread swaps it out
     and drops its reference on the next one.  Unlocked, this was a
     memcpy from a buffer that could be released halfway through.
     `view->client' is read under it too: the surface's destroy
     listener clears it on the dispatch thread.  */
  cmacs_gowl_lock ();
  if (view->client == NULL)
    {
      cmacs_gowl_unlock ();
      return;
    }
  surface = gowl_client_get_wlr_surface (view->client);
  if (surface == NULL || surface->buffer == NULL)
    {
      cmacs_gowl_unlock ();
      return;
    }

  buffer = &surface->buffer->base;
  tw = buffer->width;
  th = buffer->height;

  if (!wlr_buffer_begin_data_ptr_access (buffer,
                                         WLR_BUFFER_DATA_PTR_ACCESS_READ,
                                         &data, &fmt, &src_stride))
    {
      cmacs_gowl_unlock ();
      return;
    }

  needed = src_stride * (size_t) th;

  if (needed > view->pixel_buf_size)
    {
      g_free (view->pixel_buf);
      view->pixel_buf = g_malloc (needed);
      view->pixel_buf_size = needed;
    }

  memcpy (view->pixel_buf, data, needed);
  wlr_buffer_end_data_ptr_access (buffer);
  cmacs_gowl_unlock ();

  /* Recreate Cairo surface if dimensions changed. */
  if (view->cr_surface != NULL
      && (view->tex_w != tw || view->tex_h != th))
    {
      cairo_surface_destroy (view->cr_surface);
      view->cr_surface = NULL;
    }

  if (view->cr_surface == NULL)
    view->cr_surface = cairo_image_surface_create_for_data (
      view->pixel_buf, CAIRO_FORMAT_ARGB32, tw, th, (int) src_stride);
  else
    cairo_surface_mark_dirty (view->cr_surface);

  view->tex_w = tw;
  view->tex_h = th;
}

static gboolean
gowl_embed_view_draw (GtkWidget *widget, cairo_t *cr, gpointer data)
{
  struct gowl_embed_view *view = data;
  (void) widget;

  /* Pixels were already captured in the commit callback (which runs
     during Wayland event processing, when the compositor's EGL context
     is idle).  We just paint the stored surface here. */
  if (view->cr_surface == NULL)
    return FALSE;

  /* Scale texture to fill the widget area. */
  if (view->tex_w > 0 && view->tex_h > 0
      && view->view_w > 0 && view->view_h > 0)
    {
      double sx = (double) view->view_w / (double) view->tex_w;
      double sy = (double) view->view_h / (double) view->tex_h;
      cairo_scale (cr, sx, sy);
    }

  cairo_set_source_surface (cr, view->cr_surface, 0, 0);
  cairo_set_operator (cr, CAIRO_OPERATOR_SOURCE);
  cairo_paint (cr);

  return TRUE;
}

static gboolean
gowl_embed_view_idle_capture (gpointer data)
{
  struct gowl_embed_view *view = data;

  gboolean dirty;

  /* Cleared under the lock: the surface's destroy listener reads and
     cancels the source on the dispatch thread, and a commit there sets
     the flag.  Both BEFORE the capture, so that a commit arriving during
     it queues another; clearing the flag afterwards lost that commit, and
     the client's last frame stayed off the screen until its next one.  */
  cmacs_gowl_lock ();
  view->idle_id = 0;
  dirty = view->dirty;
  view->dirty = FALSE;
  cmacs_gowl_unlock ();
  if (!dirty || (view->widget == NULL && !view->xwidget_managed))
    return G_SOURCE_REMOVE;

  /* Read pixels via wlr_buffer CPU access (no EGL needed): no GL
     context is touched, so the GTK main thread can do it.  Under the
     compositor's lock, though: `surface->buffer' is the buffer of the
     LAST commit, and the dispatch thread swaps it out and drops its
     reference on the next one.  Reading it unlocked was a copy from a
     buffer that could be released halfway through the memcpy.  */
  gowl_embed_view_capture (view);
  if (view->widget != NULL)
    gtk_widget_queue_draw (view->widget);
#ifdef HAVE_XWIDGETS
  /* The buffer may be shown in several frames, each with a widget of its
     own, all painting this one view.  */
  if (view->xwidget_managed)
    {
      Lisp_Object tail = Vxwidget_view_list;

      FOR_EACH_TAIL_SAFE (tail)
        {
          Lisp_Object xv = XCAR (tail);

          if (XWIDGET_VIEW_P (xv)
              && XXWIDGET (XXWIDGET_VIEW (xv)->model) == view->xw
              && XXWIDGET_VIEW (xv)->widget != NULL
              && XXWIDGET_VIEW (xv)->widget != view->widget)
            gtk_widget_queue_draw (XXWIDGET_VIEW (xv)->widget);
        }
    }
#endif
  return G_SOURCE_REMOVE;
}

static void
gowl_embed_view_on_commit (struct wl_listener *listener, void *data)
{
  struct gowl_embed_view *view =
    wl_container_of (listener, view, commit);
  (void) data;

  view->dirty = TRUE;
  /* Schedule ONE capture per idle cycle.  Multiple client commits
     are batched — only the latest frame is captured.  Idle priority
     ensures the compositor finishes its output render first. */
  if (view->idle_id == 0)
    view->idle_id = g_idle_add (gowl_embed_view_idle_capture, view);
}

static void gowl_embed_view_free (struct gowl_embed_view *view);

/* Main-thread cleanup after the Wayland surface is destroyed.
   The dispatch-thread handler (on_surface_destroy) already removed
   the wl_listeners; this finishes tearing down the GTK side.  */
static gboolean
gowl_embed_view_destroy_idle (gpointer data)
{
  struct gowl_embed_view *view = data;

  /* This source is running, so there is nothing left for
     gowl_embed_view_free to cancel.  */
  cmacs_gowl_lock ();
  view->destroy_idle_id = 0;
  cmacs_gowl_unlock ();

  /* Remove from the embed_views hash table. The client pointer was
     saved in the hash key — iterate to find our entry.  */
  if (embed_views != NULL)
    {
      GHashTableIter iter;
      gpointer key, value;

      g_hash_table_iter_init (&iter, embed_views);
      while (g_hash_table_iter_next (&iter, &key, &value))
        {
          if (value == view)
            {
              g_hash_table_iter_remove (&iter);
              break;
            }
        }
    }

  if (view->xwidget_managed)
    {
      /* The widget is owned by the xwidget display system — don't
         destroy it here.  Just hide it and null our reference so
         gowl_embed_view_free won't double-free.  The xwidget system
         will destroy the widget when the xwidget itself is killed.  */
      if (view->widget != NULL)
        gtk_widget_hide (view->widget);
      gowl_embed_view_set_widget (view, NULL);

      /* The xwidget still points at this view, which is about to be
         freed.  Clear that, or killing the xwidget later frees the
         view a second time (cmacs_gowl_xwidget_teardown).  The
         client the xwidget holds is its own reference, released
         there; gowl_client_is_destroyed tells it not to close it.  */
#ifdef HAVE_XWIDGETS
      if (view->xw != NULL)
        {
          if (view->xw->gowl_view == view)
            view->xw->gowl_view = NULL;
          view->xw = NULL;
        }
#endif
    }

  gowl_embed_view_free (view);
  return G_SOURCE_REMOVE;
}

/* Called on the dispatch thread when the wlr_surface is destroyed
   (client disconnected).  Must remove wl_listeners synchronously
   before wlroots frees the signal lists.  GTK cleanup is deferred
   to the main thread via idle callback.  */
static void
gowl_embed_view_on_surface_destroy (struct wl_listener *listener, void *data)
{
  struct gowl_embed_view *view =
    wl_container_of (listener, view, destroy);
  (void) data;

  /* Detach from the surface before wlroots frees it.  This runs on
     the dispatch thread, which already holds the lock; taking it
     again (it is recursive) keeps every edit of these links under
     the same rule, which is what the source guard checks.  */
  cmacs_gowl_lock ();
  wl_list_remove (&view->commit.link);
  wl_list_init (&view->commit.link);
  wl_list_remove (&view->destroy.link);
  wl_list_init (&view->destroy.link);

  /* Cancel any pending idle capture — the surface is gone and the
     view will be freed shortly.  g_source_remove is thread-safe for
     sources on the default main context.  */
  if (view->idle_id != 0)
    {
      g_source_remove (view->idle_id);
      view->idle_id = 0;
    }

  /* Mark client gone so event/draw handlers don't dereference it.
     Under the lock: the main-thread readers check it under the same
     lock before touching the surface.  */
  view->client = NULL;

  /* Schedule GTK teardown on the main thread, and remember the
     source, so a view freed first (a DEFUN, a killed xwidget) cancels
     it instead of leaving it to free the view again.  */
  if (view->destroy_idle_id == 0)
    view->destroy_idle_id = g_idle_add (gowl_embed_view_destroy_idle, view);
  cmacs_gowl_unlock ();
}

/* Forward one GDK event on an embed view's widget to its Wayland
   client.  Runs on Emacs's thread.

   The whole of it runs under the gowl lock, and the client and its
   surface are read only once the lock is held: the surface's destroy
   listener clears `view->client' on the dispatch thread, and a surface
   looked up before the lock could be freed by the time wlroots is
   handed it (the client closing while the pointer hovers its embed).
   Every case leaves through the one unlock at the bottom.  */
static gboolean
gowl_embed_view_event (GtkWidget *widget, GdkEvent *event, gpointer data)
{
  struct gowl_embed_view *view = data;
  struct wlr_seat *seat;
  struct wlr_surface *surface;
  struct wl_display *wl_dpy;
  uint32_t time_ms;
  gboolean handled = FALSE;
  gboolean kb_owner_set = FALSE;
  gboolean kb_owner_cleared = FALSE;
  (void) widget;

  if (cmacs_gowl_compositor == NULL)
    return FALSE;

  cmacs_gowl_lock ();
  if (view->client == NULL)
    {
      cmacs_gowl_unlock ();
      return FALSE;
    }
  seat = gowl_compositor_get_wlr_seat (cmacs_gowl_compositor);
  surface = gowl_client_get_wlr_surface (view->client);
  wl_dpy = gowl_compositor_get_wl_display (cmacs_gowl_compositor);
  if (seat == NULL || surface == NULL)
    {
      cmacs_gowl_unlock ();
      return FALSE;
    }

  /* Nothing reaches an application while the session is locked: not
     pointer focus, not a click that would hand it the keyboard, not a
     key.  An event GDK queued just before the lock and delivered after
     it would otherwise take the seat from the lock surface.  */
  if (gowl_compositor_is_locked (cmacs_gowl_compositor))
    {
      cmacs_gowl_unlock ();
      return FALSE;
    }

  /* No cast: gdk_event_get_time() already returns guint32, and the mask
     makes the intent explicit without naming a type the compiler then
     flags as a -Wuseless-cast. */
  time_ms = gdk_event_get_time (event) & 0xFFFFFFFF;

  switch (event->type)
    {
    case GDK_ENTER_NOTIFY:
      /* Pointer focus only — keyboard focus is given on click so that
         ESC can reliably return control to Emacs without hover
         immediately re-focusing the embedded client. */
      wlr_seat_pointer_notify_enter (seat, surface,
                                     event->crossing.x, event->crossing.y);
      handled = TRUE;
      break;

    case GDK_LEAVE_NOTIFY:
      wlr_seat_pointer_notify_clear_focus (seat);
      handled = TRUE;
      break;

    case GDK_MOTION_NOTIFY:
      /* Ensure pointer focus — GDK_ENTER_NOTIFY may not have fired
         if the widget appeared under an already-stationary pointer. */
      wlr_seat_pointer_notify_enter (seat, surface,
                                     event->motion.x, event->motion.y);
      wlr_seat_pointer_notify_motion (seat, time_ms,
                                      event->motion.x, event->motion.y);
      handled = TRUE;
      break;

    case GDK_BUTTON_PRESS:
    case GDK_BUTTON_RELEASE:
      {
        uint32_t btn;
        enum wl_pointer_button_state state;

        /* GDK button 1..5 → Linux BTN_LEFT..BTN_EXTRA */
        btn = event->button.button - 1 + 0x110; /* BTN_LEFT = 0x110 */
        state = (event->type == GDK_BUTTON_PRESS)
          ? WL_POINTER_BUTTON_STATE_PRESSED
          : WL_POINTER_BUTTON_STATE_RELEASED;

        /* Ensure pointer focus — see GDK_MOTION_NOTIFY comment. */
        wlr_seat_pointer_notify_enter (seat, surface,
                                       event->button.x, event->button.y);
        wlr_seat_pointer_notify_button (seat, time_ms, btn, state);
        /* Click gives keyboard focus to the embedded client.
           Pass the actual keyboard state so the client doesn't
           get desynced after repeated focus cycles.

           Skipped while a layer surface holds the keyboard: a
           launcher covers the output, so a click landing on an
           embed underneath it is not the user asking to type
           there -- taking the keyboard would leave the launcher
           visible and deaf. */
        if (event->type == GDK_BUTTON_PRESS
            && !cmacs_gowl_keyboard_is_grabbed ())
          {
            struct wlr_keyboard *kb = wlr_seat_get_keyboard (seat);
            if (kb)
              wlr_seat_keyboard_notify_enter (seat, surface,
                                              kb->keycodes,
                                              kb->num_keycodes,
                                              &kb->modifiers);
            else
              wlr_seat_keyboard_notify_enter (seat, surface,
                                              NULL, 0, NULL);
          }
        kb_owner_set = TRUE;
        handled = TRUE;
        break;
      }

    case GDK_SCROLL:
      {
        double dx = 0, dy = 0;
        int32_t dx120, dy120;
        enum wl_pointer_axis_source source;

        if (event->scroll.direction == GDK_SCROLL_SMOOTH)
          {
            dx = event->scroll.delta_x * 15.0;
            dy = event->scroll.delta_y * 15.0;
          }
        else if (event->scroll.direction == GDK_SCROLL_UP)
          dy = -15.0;
        else if (event->scroll.direction == GDK_SCROLL_DOWN)
          dy = 15.0;
        else if (event->scroll.direction == GDK_SCROLL_LEFT)
          dx = -15.0;
        else if (event->scroll.direction == GDK_SCROLL_RIGHT)
          dx = 15.0;

        /* The discrete amount is in 120ths of a wheel notch, and a
           notch is 15 above.  A client that trusts it (Firefox, GTK 4)
           scrolled an eighth of the way while this passed 15 for a
           notch.  A delta too small to make one unit is not a wheel
           click at all, and a WHEEL source with no discrete amount
           scrolls nothing in such a client: say CONTINUOUS then.  One
           source for both axes, because a frame has only one.  */
        dx120 = (int32_t) lround (dx * 8.0);
        dy120 = (int32_t) lround (dy * 8.0);
        source = (dx120 != 0 || dy120 != 0
                  ? WL_POINTER_AXIS_SOURCE_WHEEL
                  : WL_POINTER_AXIS_SOURCE_CONTINUOUS);

        /* Ensure pointer focus — see GDK_MOTION_NOTIFY comment. */
        wlr_seat_pointer_notify_enter (seat, surface,
                                       event->scroll.x, event->scroll.y);
        wlr_seat_pointer_notify_axis (seat, time_ms,
                                      WL_POINTER_AXIS_VERTICAL_SCROLL,
                                      dy,
                                      dy120,
                                      source,
                                      WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL);
        if (dx != 0.0)
          wlr_seat_pointer_notify_axis (seat, time_ms,
                                        WL_POINTER_AXIS_HORIZONTAL_SCROLL,
                                        dx,
                                        dx120,
                                        source,
                                        WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL);
        handled = TRUE;
        break;
      }

    case GDK_KEY_PRESS:
    case GDK_KEY_RELEASE:
      {
        /* Escape returns keyboard focus to Emacs. */
        if (event->type == GDK_KEY_PRESS
            && event->key.keyval == GDK_KEY_Escape
            && view->emacs_frame != NULL)
          {
            /* Tell the Wayland client it lost keyboard focus.
               The forwarder in xwidget.c manages the focus state —
               do NOT call gtk_widget_grab_focus here, as that
               triggers spurious frame focus-out events. */
            if (!cmacs_gowl_keyboard_is_grabbed ())
              wlr_seat_keyboard_notify_clear_focus (seat);
            kb_owner_cleared = TRUE;
            handled = TRUE;
            break;
          }

        /* Forward other keys to the embedded Wayland client. */
        {
          uint32_t keycode = event->key.hardware_keycode - 8;
          enum wl_keyboard_key_state wl_state =
            (event->type == GDK_KEY_PRESS)
            ? WL_KEYBOARD_KEY_STATE_PRESSED
            : WL_KEYBOARD_KEY_STATE_RELEASED;
          wlr_seat_keyboard_notify_key (seat, time_ms, keycode, wl_state);
        }
        handled = TRUE;
        break;
      }

    default:
      break;
    }

  /* Flush now so the client sees the events without waiting for the
     dispatch thread to wake for an unrelated reason.  */
  if (handled && wl_dpy != NULL)
    wl_display_flush_clients (wl_dpy);
  cmacs_gowl_unlock ();

  if (kb_owner_set)
    direct_embed_kb_owner = view;
  else if (kb_owner_cleared)
    direct_embed_kb_owner = NULL;
  return handled;
}

static void
gowl_embed_view_free (struct gowl_embed_view *view)
{
  if (view == NULL)
    return;

  if (view == direct_embed_kb_owner)
    direct_embed_kb_owner = NULL;

  /* The listeners live on the surface's signal lists, which the
     dispatch thread walks on every commit.  Freed from the main
     thread (GTK teardown) as well as from a DEFUN, so the unlink is
     locked here rather than at each caller; the lock is recursive.  */
  cmacs_gowl_lock ();
  wl_list_remove (&view->commit.link);
  wl_list_init (&view->commit.link);
  wl_list_remove (&view->destroy.link);
  wl_list_init (&view->destroy.link);

  if (view->idle_id != 0)
    {
      g_source_remove (view->idle_id);
      view->idle_id = 0;
    }

  /* The surface may already be gone, with its teardown queued for the
     main thread.  This free is that teardown now; the queued one
     would run on freed memory.  */
  if (view->destroy_idle_id != 0)
    {
      g_source_remove (view->destroy_idle_id);
      view->destroy_idle_id = 0;
    }
  view->client = NULL;
  cmacs_gowl_unlock ();

#ifdef HAVE_XWIDGETS
  /* Never leave the xwidget naming a freed view.  */
  if (view->xw != NULL && view->xw->gowl_view == view)
    view->xw->gowl_view = NULL;
  view->xw = NULL;
#endif

  if (view->widget != NULL)
    {
      GtkWidget *widget = view->widget;

      gowl_embed_view_set_widget (view, NULL);
      gtk_widget_destroy (widget);
    }

  if (view->cr_surface != NULL)
    {
      cairo_surface_destroy (view->cr_surface);
      view->cr_surface = NULL;
    }

  g_free (view->pixel_buf);
  view->pixel_buf = NULL;

  g_free (view);
}

/* Give keyboard focus to the Wayland client embedded in XW.
   Called from the event forwarder in xwidget.c when the pointer enters
   a gowl xwidget area (focus-follows-mouse).  */
void
cmacs_gowl_xwidget_keyboard_enter (struct xwidget *xw)
{
  struct gowl_embed_view *gview;
  struct wlr_seat *seat;
  struct wlr_surface *surface;
  struct wlr_keyboard *kb;

  /* Xwidget focus-follows-mouse overrides direct-embed click-to-focus. */
  direct_embed_kb_owner = NULL;

  gview = xw->gowl_view;
  if (gview == NULL || cmacs_gowl_compositor == NULL)
    return;

  /* Lock first, then look: the surface's destroy listener clears
     `gview->client' on the dispatch thread, and a surface looked up
     before the lock could be freed by the time wlroots gets it.  */
  cmacs_gowl_lock ();
  seat = gowl_compositor_get_wlr_seat (cmacs_gowl_compositor);
  surface = (gview->client != NULL
             ? gowl_client_get_wlr_surface (gview->client) : NULL);

  /* Focus-follows-mouse must not fight a launcher for the keyboard:
     the pointer crossing an xwidget while wofi is up is incidental,
     not intent.  See cmacs_gowl_keyboard_is_grabbed. */
  if (seat == NULL || surface == NULL || cmacs_gowl_keyboard_is_grabbed ())
    {
      cmacs_gowl_unlock ();
      return;
    }

  kb = wlr_seat_get_keyboard (seat);
  if (kb)
    wlr_seat_keyboard_notify_enter (seat, surface,
                                    kb->keycodes, kb->num_keycodes,
                                    &kb->modifiers);
  else
    wlr_seat_keyboard_notify_enter (seat, surface, NULL, 0, NULL);
  wl_display_flush_clients (
    gowl_compositor_get_wl_display (cmacs_gowl_compositor));
  cmacs_gowl_unlock ();
}

/* Defined with the focus-redirect helpers below.  */
static gboolean cmacs_gowl_focus_on_embed (GowlCompositor *comp);
static GowlClient *cmacs_gowl_find_emacs_client (GowlCompositor *comp);
static void cmacs_gowl_wlr_focus_client (GowlCompositor *comp,
                                         GowlClient *target);

/* Take keyboard focus back from an embedded Wayland client.
   Called from the event forwarder in xwidget.c when the pointer
   leaves a gowl xwidget area or on Escape.

   Under `--gowl' the keyboard goes back to Emacs's own frame, which
   is a gowl client: clearing seat focus there, as this did when it
   was written for nested mode, left NOBODY with the keyboard while
   gowl's bookkeeping still said Emacs had it -- hover across an
   org-ex widget without clicking and every key typed afterwards went
   nowhere.  Nested, Emacs is not a client of this compositor, so
   clearing is the only way to take the keyboard from the embed.  */
void
cmacs_gowl_xwidget_keyboard_leave (void)
{
  /* Don't clear compositor keyboard focus if a direct gowl-embed view
     owns it (click-to-focus model).  The xwidget's focus-follows-mouse
     leave should not interfere with a persistent click-based focus.  */
  struct wlr_seat *seat;
  GowlClient *emacs_client;

  if (direct_embed_kb_owner != NULL || cmacs_gowl_compositor == NULL)
    return;

  /* Lock before asking the compositor for anything.  */
  cmacs_gowl_lock ();
  seat = gowl_compositor_get_wlr_seat (cmacs_gowl_compositor);
  /* A launcher, an X11 popup grab or the session lock holds the
     keyboard: clearing it would leave that surface deaf -- with the
     lock screen up, unable to take the password.  */
  /* And only from an embed: the leave of a pointer crossing Emacs's
     frame must not pull the keyboard out of another application the
     user had focused.  */
  if (seat != NULL && !cmacs_gowl_keyboard_is_grabbed ()
      && cmacs_gowl_focus_on_embed (cmacs_gowl_compositor))
    {
      emacs_client = cmacs_gowl_find_emacs_client (cmacs_gowl_compositor);
      if (emacs_client != NULL)
        cmacs_gowl_wlr_focus_client (cmacs_gowl_compositor, emacs_client);
      else
        wlr_seat_keyboard_notify_clear_focus (seat);
      wl_display_flush_clients (
        gowl_compositor_get_wl_display (cmacs_gowl_compositor));
    }
  cmacs_gowl_unlock ();
}

/* ── Keyboard shortcut inhibition for nested mode ────────────────────
 *
 * When gowl runs nested inside another Wayland compositor (e.g. GNOME),
 * the parent compositor intercepts keyboard shortcuts (Super, Alt+Tab,
 * etc.) before they reach gowl.  We use the zwp_keyboard_shortcuts_
 * inhibit_manager_v1 protocol to tell the parent compositor to pass
 * ALL key events through to gowl's output surface.
 */

static struct zwp_keyboard_shortcuts_inhibit_manager_v1 *shortcuts_mgr = NULL;
static struct wl_seat *parent_seat = NULL;
/* The parent display the proxies above and below live on.  It is the
   wl backend's connection, so it goes with the compositor: see
   cmacs_gowl_forget_parent_shortcuts.  */
static struct wl_display *shortcuts_parent_dpy = NULL;

/* One inhibitor per nested output surface.  A multi-monitor nested
   session gets one parent surface per output, and the parent only
   honours the inhibitor belonging to the surface that currently holds
   its keyboard focus — so every surface needs its own. */
#define CMACS_GOWL_MAX_INHIBITORS 16
static struct zwp_keyboard_shortcuts_inhibitor_v1
  *shortcuts_inhibitors[CMACS_GOWL_MAX_INHIBITORS];
static int n_shortcuts_inhibitors = 0;

/* The parent compositor tells us when inhibition actually takes hold
   (it only does so while our surface is focused).  These are the only
   direct evidence that Super really is ours, so log both. */
static void
shortcuts_inhibitor_handle_active (
  void *data, struct zwp_keyboard_shortcuts_inhibitor_v1 *inhibitor)
{
  g_debug ("gowl: parent-compositor shortcut inhibition ACTIVE "
           "(Super and friends now reach gowl)");
}

static void
shortcuts_inhibitor_handle_inactive (
  void *data, struct zwp_keyboard_shortcuts_inhibitor_v1 *inhibitor)
{
  g_debug ("gowl: parent-compositor shortcut inhibition inactive "
           "(nested surface unfocused)");
}

static const struct zwp_keyboard_shortcuts_inhibitor_v1_listener
shortcuts_inhibitor_listener = {
  shortcuts_inhibitor_handle_active,
  shortcuts_inhibitor_handle_inactive,
};

static void
registry_handle_global (void *data, struct wl_registry *registry,
                        uint32_t name, const char *interface,
                        uint32_t version)
{
  if (strcmp (interface,
             zwp_keyboard_shortcuts_inhibit_manager_v1_interface.name) == 0)
    shortcuts_mgr = wl_registry_bind (
      registry, name,
      &zwp_keyboard_shortcuts_inhibit_manager_v1_interface, 1);
  else if (strcmp (interface, "wl_seat") == 0 && parent_seat == NULL)
    parent_seat = wl_registry_bind (registry, name,
                                    &wl_seat_interface, 1);
}

static void
registry_handle_global_remove (void *data, struct wl_registry *registry,
                               uint32_t name)
{
  /* nothing */
}

static const struct wl_registry_listener registry_listener = {
  registry_handle_global,
  registry_handle_global_remove,
};

/* Request shortcut inhibition from the parent compositor.
   Must be called after gowl_compositor_start() in nested mode,
   BEFORE the dispatch thread starts (roundtrips the parent display
   which is safe since the parent compositor is a separate process).

   This is the same mechanism a VM viewer or remote-desktop client uses
   to "grab" the keyboard: while our surface has the parent's keyboard
   focus, the parent stops running its own bindings (GNOME's Super
   overview, Alt+Tab, …) and forwards the raw keys to us instead.

   Every failure path logs — a silent no-op here is indistinguishable
   from a compositor that just ignores us, and that cost us once
   already (see the multi-backend note below).

   NOT static — called from emacs.c --gowl handler and Fgowl_start. */
void
cmacs_gowl_inhibit_parent_shortcuts (GowlCompositor *comp)
{
  struct wl_display *parent_dpy = NULL;
  struct wl_registry *registry;
  GList *monitors, *l;
  int n_wl_outputs = 0;

  if (comp == NULL)
    return;

  if (n_shortcuts_inhibitors > 0)
    return;  /* already inhibited */

  /* Find the parent display via the OUTPUTS, not the compositor's
     top-level backend.  gowl builds its backend with
     wlr_backend_autocreate(), which always wraps the real backend in a
     multi-backend — so wlr_backend_is_wl() on it is ALWAYS false, even
     when nested, and testing it here silently disabled inhibition
     entirely.  gowl's own nested detection (on_new_output) checks
     wlr_output_is_wl() for exactly this reason; do the same.

     The monitor list is transfer-none: borrow it, never free it. */
  monitors = gowl_compositor_get_monitors (comp);
  for (l = monitors; l != NULL; l = l->next)
    {
      struct wlr_output *output =
        gowl_monitor_get_wlr_output (GOWL_MONITOR (l->data));

      if (output == NULL || !wlr_output_is_wl (output))
        continue;

      n_wl_outputs++;
      if (parent_dpy == NULL && output->backend != NULL
          && wlr_backend_is_wl (output->backend))
        parent_dpy = wlr_wl_backend_get_remote_display (output->backend);
    }

  if (n_wl_outputs == 0)
    {
      g_debug ("gowl: no nested Wayland outputs — running on DRM, "
               "nothing to inhibit");
      return;
    }

  if (parent_dpy == NULL)
    {
      g_warning ("gowl: nested output found but no remote display; "
                 "parent compositor keeps Super/Alt-Tab");
      return;
    }

  /* Bind the shortcut inhibitor manager and a wl_seat from
     the parent compositor via its registry. */
  shortcuts_parent_dpy = parent_dpy;
  registry = wl_display_get_registry (parent_dpy);
  wl_registry_add_listener (registry, &registry_listener, NULL);
  wl_display_roundtrip (parent_dpy);
  wl_registry_destroy (registry);

  if (shortcuts_mgr == NULL)
    {
      g_warning ("gowl: parent compositor does not implement "
                 "zwp_keyboard_shortcuts_inhibit_manager_v1; "
                 "its shortcuts (Super) cannot be captured");
      return;
    }
  if (parent_seat == NULL)
    {
      g_warning ("gowl: parent compositor exposes no wl_seat; "
                 "cannot request shortcut inhibition");
      return;
    }

  /* Inhibit on every nested output surface. */
  for (l = monitors; l != NULL; l = l->next)
    {
      struct wlr_output *output =
        gowl_monitor_get_wlr_output (GOWL_MONITOR (l->data));
      struct wl_surface *surface;
      struct zwp_keyboard_shortcuts_inhibitor_v1 *inhibitor;

      if (output == NULL || !wlr_output_is_wl (output))
        continue;
      if (n_shortcuts_inhibitors >= CMACS_GOWL_MAX_INHIBITORS)
        break;

      /* wlr_wl_output_get_surface() asserts on non-wl outputs; the
         wlr_output_is_wl() test above is what makes this safe. */
      surface = wlr_wl_output_get_surface (output);
      if (surface == NULL)
        {
          g_warning ("gowl: nested output %s has no parent surface",
                     output->name ? output->name : "(unnamed)");
          continue;
        }

      inhibitor =
        zwp_keyboard_shortcuts_inhibit_manager_v1_inhibit_shortcuts (
          shortcuts_mgr, surface, parent_seat);
      if (inhibitor == NULL)
        continue;

      zwp_keyboard_shortcuts_inhibitor_v1_add_listener (
        inhibitor, &shortcuts_inhibitor_listener, NULL);
      shortcuts_inhibitors[n_shortcuts_inhibitors++] = inhibitor;
    }

  wl_display_roundtrip (parent_dpy);

  if (n_shortcuts_inhibitors == 0)
    g_warning ("gowl: failed to inhibit parent-compositor shortcuts");
  else
    g_debug ("gowl: requested shortcut inhibition on %d nested "
             "output surface(s)", n_shortcuts_inhibitors);
}

/* Destroy every proxy cmacs_gowl_inhibit_parent_shortcuts made, and
   forget them.  They belong to one compositor's wl backend connection
   to the parent compositor, which is disconnected when that compositor
   is finalized; kept past `gowl-stop' they made the next `gowl-start'
   answer "already inhibited" (the parent kept Super and Alt-Tab), or
   hand a seat proxy of a dead display to the new one's request.
   Called from cmacs_gowl_forget_compositor_state, while the compositor
   -- and so the parent display -- is still alive and the dispatch
   thread has been joined, so nothing else is using the display.  */
static void
cmacs_gowl_forget_parent_shortcuts (void)
{
  int i;

  for (i = 0; i < n_shortcuts_inhibitors; i++)
    if (shortcuts_inhibitors[i] != NULL)
      zwp_keyboard_shortcuts_inhibitor_v1_destroy (shortcuts_inhibitors[i]);
  memset (shortcuts_inhibitors, 0, sizeof shortcuts_inhibitors);
  n_shortcuts_inhibitors = 0;

  if (shortcuts_mgr != NULL)
    zwp_keyboard_shortcuts_inhibit_manager_v1_destroy (shortcuts_mgr);
  shortcuts_mgr = NULL;

  /* Bound at version 1, which has no release request.  */
  if (parent_seat != NULL)
    wl_seat_destroy (parent_seat);
  parent_seat = NULL;

  /* Send the destroys now: nothing will flush this display again.  */
  if (shortcuts_parent_dpy != NULL)
    wl_display_flush (shortcuts_parent_dpy);
  shortcuts_parent_dpy = NULL;
}

/* ── Compositor dispatch thread ───────────────────────────────────────
 *
 * The gowl compositor and Emacs's GDK Wayland client share the same
 * process.  GDK does blocking wl_display_roundtrip_queue() calls that
 * wait for the compositor to respond — but the compositor can only
 * respond when wl_event_loop_dispatch() runs.  If both are on the same
 * thread, this is a deadlock.
 *
 * Solution: run the compositor event loop in a dedicated pthread.
 * The thread dispatches wl_event_loop with poll(), so it responds to
 * GDK's roundtrips without blocking the main thread (and vice versa).
 *
 * Thread safety: Emacs DEFUNs that access compositor state acquire
 * cmacs_gowl_mutex before reading/writing.  The dispatch thread holds
 * the mutex during wl_event_loop_dispatch() (which fires wlroots
 * callbacks that mutate compositor state).  Between dispatches the
 * mutex is released so DEFUNs can proceed without delay.
 *
 * Note: Wave 2 attempted to replace this with a GSource attached to
 * cmacs_glib_get_context(), relying on Emacs's main loop to pump
 * it.  That works once the main loop is running but fatally deadlocks
 * during pgtk_term_init → gtk_init → wl_display_roundtrip_queue,
 * which runs before the Emacs event loop is entered.  The pthread
 * is load-bearing during compositor bootstrap.  The GSource
 * implementation, CmacsGowlLoopSource in cmacs-gowl-loop.c, is
 * retired and compiled out: it dispatched without the gowl lock.
 */

#include <poll.h>
#include <sys/eventfd.h>
#include <stdint.h>

static pthread_t cmacs_gowl_thread;
static volatile int cmacs_gowl_thread_running = 0;

/* eventfd used to wake the dispatch thread out of poll(): on shutdown,
   so it notices the running flag going to 0 (else pthread_join()
   hangs), and after every Emacs-thread release of the gowl lock, so
   what was done under it is flushed and dispatched now (see
   cmacs_gowl_unlock).

   Created once and never closed.  Any thread may write it from
   cmacs_gowl_unlock, including while `gowl-stop' runs; closing it
   would let such a write land on whatever the descriptor number was
   reused for.  */
static int cmacs_gowl_wake_fd = -1;

static void
cmacs_gowl_wake_dispatch (void)
{
  int fd = cmacs_gowl_wake_fd;

  if (fd >= 0 && cmacs_gowl_thread_running)
    {
      uint64_t val = 1;
      ssize_t r = write (fd, &val, sizeof val);
      (void) r;
    }
}

/* cmacs_gowl_mutex is defined near the top of this file. */

/* Defined with cmacs_gowl_replace_config, below: takes up a config
   the compositor put in place by itself.  */
static void cmacs_gowl_adopt_config (GowlCompositor *comp);

static void cmacs_gowl_run_config_reloaded (void);

static void *
cmacs_gowl_dispatch_thread (void *data)
{
  GowlCompositor *comp = (GowlCompositor *) data;
  struct wl_display *wl_dpy = gowl_compositor_get_wl_display (comp);
  struct wl_event_loop *loop = gowl_compositor_get_event_loop (comp);
  int fd = wl_event_loop_get_fd (loop);
  struct pollfd pfds[2];

  /* Lets cmacs_gowl_unlock skip the wake for this thread's own
     callbacks: it is about to flush and go back to poll() anyway.  */
  cmacs_gowl_on_dispatch_thread = true;

  pfds[0].fd = fd;
  pfds[0].events = POLLIN;
  pfds[1].fd = cmacs_gowl_wake_fd;
  pfds[1].events = POLLIN;

  while (cmacs_gowl_thread_running)
    {
      /* Block indefinitely until either the wl_event_loop fd (wayland
         clients, DRM vblank, internal timers such as the bar tick) or
         the wake eventfd (shutdown signal) becomes readable.  No fixed
         timeout — polling at 60 Hz at idle was pinning the CPU and
         blocking deeper C-states on battery. */
      pfds[0].revents = 0;
      pfds[1].revents = 0;
      if (poll (pfds, 2, -1) < 0)
        {
          if (errno == EINTR)
            continue;
          break;
        }

      /* Drain the wake fd so the next poll() blocks again. */
      if (pfds[1].revents & POLLIN)
        {
          uint64_t val;
          ssize_t r = read (cmacs_gowl_wake_fd, &val, sizeof val);
          (void) r;
        }

      if (!cmacs_gowl_thread_running)
        break;

      pthread_mutex_lock (&cmacs_gowl_mutex);
      wl_display_flush_clients (wl_dpy);
      wl_event_loop_dispatch (loop, 0);
      /* A `reload-config' bind, gesture or menu row, or `gowl-msg
         reload', has just swapped the config: put what Lisp added to
         the old one back before another key is read.  One pointer and
         one lookup when nothing changed.  */
      cmacs_gowl_adopt_config (comp);
      wl_display_flush_clients (wl_dpy);
      pthread_mutex_unlock (&cmacs_gowl_mutex);
    }

  return NULL;
}

/* Forward declaration for the prefix-key intercept (defined after
   the embed helpers). */
static gboolean cmacs_gowl_key_intercept (GowlCompositor *comp,
                                           guint modifiers, guint keysym,
                                           guint keycode, gboolean pressed,
                                           gpointer data);
static void cmacs_gowl_connect_dbus_signals (GowlCompositor *comp);
/* Connects `recording-finished' on a recording module once; defined
   with the screen-recording DEFUNs.  */
static void cmacs_gowl_recording_watch (GowlModule *mod);

/* Client-map callback: force-embed clients when embeds are pending.
   Runs on the dispatch thread (mutex held). */
static void
cmacs_gowl_client_map (GowlCompositor *comp, GowlClient *client,
                        gpointer data)
{
  (void) data;

  /* An expectation nobody met in time is dropped rather than left
     armed for whatever maps next.  */
  if (cmacs_embed_pending_count > 0
      && g_get_monotonic_time () > cmacs_embed_pending_deadline)
    cmacs_embed_pending_count = 0;

  /* If this client was already caught by prefloat PID matching,
     it's already embedded -- and when an expectation was armed for its
     PID (or for no PID), that is the embed it was for, so it is used
     up.  Another program's expectation is left alone.  A staged window
     is embedded to the compositor too, but no `gowl-embed' asked for
     it.  */
  if (gowl_client_get_embedded (client))
    {
      if (cmacs_embed_pending_count > 0
          && !gowl_compositor_client_is_staged (comp, client))
        cmacs_embed_pending_remove (
          cmacs_embed_pending_match (gowl_client_get_pid (client), FALSE));
      return;
    }

  /* If we're expecting an embed (flatpak, etc.), claim this client. */
  if (cmacs_embed_pending_count > 0)
    {
      cmacs_embed_pending_remove (
        cmacs_embed_pending_match (gowl_client_get_pid (client), TRUE));
      gowl_client_set_embedded (client, TRUE);
      gowl_client_set_floating (client, TRUE);
      gowl_client_set_visible (client, FALSE);
      gowl_compositor_reparent_client (comp, client,
                                       GOWL_SCENE_LAYER_OVERLAY);
      gowl_compositor_arrange (comp, gowl_client_get_monitor (client));
    }
}

/* ── Custom keybind action: run Elisp from a compositor key ──────────
 *
 * A `custom' keybind carries an Elisp form as its arg.  gowl calls the
 * handler below from key dispatch, which runs on the COMPOSITOR
 * thread -- so it must not touch the Lisp VM.  It hands the form to
 * the Emacs main loop with g_idle_add, exactly as the clipboard bridge
 * does, and the idle callback evaluates it there through
 * cmacs_dispatch_eval (which carries the waiting_for_input guard and
 * the condition-case; under --gowl an error escaping into
 * signal_or_quit would abort the whole session).
 *
 * The consequence is that the eval is asynchronous: the key is
 * consumed immediately and the form runs on the next main-loop turn.
 * For a volume step or a menu that is invisible, and it is the only
 * safe option -- blocking the compositor thread on the Lisp VM would
 * stall every client's frame callbacks. */

static gboolean
cmacs_gowl_custom_action_idle (gpointer data)
{
  gchar *form = (gchar *) data;
  GError *err = NULL;
  gchar *result;

  result = cmacs_dispatch_eval (form, &err);
  if (result == NULL)
    {
      /* A broken form in a keybind should say so once, not wedge the
         session or fail silently on every press. */
      g_warning ("gowl custom keybind failed: %s (form was: %s)",
                 err != NULL ? err->message : "unknown error", form);
      g_clear_error (&err);
    }
  g_free (result);
  g_free (form);

  return G_SOURCE_REMOVE;
}

static gboolean
cmacs_gowl_custom_action (GowlCompositor *comp,
                           const gchar    *arg,
                           gpointer        data)
{
  (void) comp;
  (void) data;

  if (arg == NULL || arg[0] == '\0')
    return FALSE;

  g_idle_add (cmacs_gowl_custom_action_idle, g_strdup (arg));
  return true;
}

/* The compositor was told to end the session (its "shutdown" signal,
   emitted by gowl_compositor_quit): a `quit' bind that is not cmacs's
   own, the on-screen menu's "Log out", `gowl-msg action quit', or the
   close button of a nested gowl.

   Standalone gowl leaves its main loop next.  cmacs's dispatch loop
   does not end with wl_display_terminate, and must not: the compositor
   is this Emacs, and there may be unsaved buffers.  So the session
   used to go on, without its suspend lock and with its systemd targets
   stopped.  End it the way C-x C-c does instead, on the main thread.
   The argument says that gowl has let go of those two things whatever
   the person answers; cmacs's own Super+Shift+q goes to
   `cmacs-gowl-quit' without coming through here, so there "no" costs
   nothing.

   `gowl-stop' emits this too, after it has stopped the thread.  */
static void
cmacs_gowl_on_shutdown (GowlCompositor *comp, gpointer data)
{
  (void) comp;
  (void) data;

  if (!cmacs_gowl_thread_running)
    return;
  g_idle_add (cmacs_gowl_custom_action_idle,
              g_strdup ("(progn (require 'cmacs-gowl)"
                        " (cmacs-gowl-quit t))"));
}

void
cmacs_gowl_start_thread (void)
{
  cmacs_gowl_ensure_mutex ();

  if (cmacs_gowl_thread_running || cmacs_gowl_compositor == NULL)
    return;

  /* Register callbacks before the dispatch thread starts.  The
     prefix-key intercept is always installed; whether it does
     anything is gated on the compositor's `prefix-key-policy'
     property (NULL = standalone behaviour, policy = redirect). */
  gowl_compositor_set_key_intercept (cmacs_gowl_compositor,
                                     cmacs_gowl_key_intercept,
                                     NULL);
  gowl_compositor_set_custom_action_handler (cmacs_gowl_compositor,
                                             cmacs_gowl_custom_action,
                                             NULL);
  gowl_compositor_set_client_map_callback (cmacs_gowl_compositor,
                                           cmacs_gowl_client_map,
                                           NULL);
  cmacs_gowl_connect_dbus_signals (cmacs_gowl_compositor);

  if (cmacs_gowl_wake_fd < 0)
    {
      cmacs_gowl_wake_fd = eventfd (0, EFD_CLOEXEC | EFD_NONBLOCK);
      if (cmacs_gowl_wake_fd < 0)
        {
          fprintf (stderr,
                   "cmacs: eventfd() failed for gowl wake-up: %s\n",
                   strerror (errno));
          return;
        }
    }

  cmacs_gowl_thread_running = 1;
  if (pthread_create (&cmacs_gowl_thread, NULL,
                      cmacs_gowl_dispatch_thread,
                      cmacs_gowl_compositor) != 0)
    {
      /* The eventfd stays: see cmacs_gowl_wake_fd.  */
      cmacs_gowl_thread_running = 0;
      fprintf (stderr, "cmacs: failed to create gowl dispatch thread\n");
    }
}

static void
cmacs_gowl_stop_thread (void)
{
  if (!cmacs_gowl_thread_running)
    return;

  cmacs_gowl_thread_running = 0;

  /* Wake the dispatch thread out of poll() so it observes the flag. */
  if (cmacs_gowl_wake_fd >= 0)
    {
      uint64_t val = 1;
      ssize_t r = write (cmacs_gowl_wake_fd, &val, sizeof val);
      (void) r;
    }

  pthread_join (cmacs_gowl_thread, NULL);

  /* The eventfd is kept for the next compositor; see
     cmacs_gowl_wake_fd.  A wake written after this point is drained
     by the next dispatch thread's first poll().  */
}

/* ── Helper: get focused monitor ──────────────────────────────────── */

static GowlMonitor *
gowl_get_focused_monitor (void)
{
  GList *monitors;

  if (cmacs_gowl_compositor == NULL)
    return NULL;

  /* The focused client's monitor, then the selected one, then the
     first output that is on and in the layout, and only then the list
     head.  The selected output was never asked: with no focused
     client (an empty tag) the list head won, which docked is often
     the lid-closed panel, so `(gowl-view-tags 4)' or
     `(gowl-set-monitor-scale 1.5)' changed a dark screen.  */
  {
    GowlClient *focused;
    GowlMonitor *sel;
    GList *l;

    focused = gowl_compositor_get_focused_client (cmacs_gowl_compositor);
    if (focused != NULL)
      {
        gpointer mon = gowl_client_get_monitor (focused);
        if (mon != NULL)
          return GOWL_MONITOR (mon);
      }

    sel = gowl_compositor_get_selected_monitor (cmacs_gowl_compositor);
    if (sel != NULL)
      return sel;

    monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
    for (l = monitors; l != NULL; l = l->next)
      if (gowl_monitor_is_usable (GOWL_MONITOR (l->data)))
        return GOWL_MONITOR (l->data);
  }

  if (monitors != NULL)
    return GOWL_MONITOR (monitors->data);

  return NULL;
}

GowlMonitor *
cmacs_gowl_focused_monitor (void)
{
  return gowl_get_focused_monitor ();
}

/* Helper: resolve optional MONITOR arg or use focused. */
static GowlMonitor *
gowl_resolve_monitor (Lisp_Object monitor)
{
  if (!NILP (monitor))
    {
      GObject *obj = cmacs_gobject_unwrap (monitor);
      if (obj == NULL || !GOWL_IS_MONITOR (obj))
        error ("Not a GowlMonitor");
      /* An unplugged output: gowl cleared its wlr_output, and acting on
         it (arrange, set a mode, a tag) would reach state that is gone.
         Only `gowl-monitor-info' may still look at it; see
         gowl_resolve_monitor_for_query.  */
      if (gowl_monitor_get_wlr_output (GOWL_MONITOR (obj)) == NULL)
        xsignal1 (Qgowl_error, build_string ("monitor is gone"));
      return GOWL_MONITOR (obj);
    }
  return gowl_get_focused_monitor ();
}

/* Helper: unwrap a monitor arg for a pure question about it, unplugged
   or not.  A `monitor-removed' hook runs on Emacs's thread after
   wlroots has freed the output (the handler is deferred off the
   dispatch thread, holding a ref on the GowlMonitor).  gowl clears the
   monitor's wlr_output when the output goes, so its getters answer
   "nothing" and `gowl_monitor_get_name' answers the name the output
   had -- which is what such a hook needs to drop what it keyed on.  */
static GowlMonitor *
gowl_resolve_monitor_for_query (Lisp_Object monitor)
{
  if (!NILP (monitor))
    {
      GObject *obj = cmacs_gobject_unwrap (monitor);
      if (obj == NULL || !GOWL_IS_MONITOR (obj))
        error ("Not a GowlMonitor");
      return GOWL_MONITOR (obj);
    }
  return gowl_get_focused_monitor ();
}

/* Helper: unwrap a client arg, refusing one whose window is gone.

   A Lisp wrapper holds a reference to its GowlClient, so the object
   outlives the window: after the window is destroyed every pointer in
   it to wlroots state is dangling, and handing it to gowl (close it,
   move it, focus it) reached freed memory.  gowl marks such an object
   (gowl_client_is_destroyed, set by the destroy handler on the
   dispatch thread under the gowl lock), and every DEFUN taking a
   client comes through here, so the refusal is in one place.  */
static GowlClient *
gowl_resolve_client (Lisp_Object client)
{
  GObject *obj = cmacs_gobject_unwrap (client);
  if (obj == NULL || !GOWL_IS_CLIENT (obj))
    error ("Not a GowlClient");
  if (gowl_client_is_destroyed (GOWL_CLIENT (obj)))
    xsignal1 (Qgowl_error, build_string ("window is gone"));
  return GOWL_CLIENT (obj);
}

/* Helper: unwrap a client arg for a pure question about it, destroyed
   or not.  gowl clears a destroyed client's toplevel pointers, so its
   getters answer as for an unmapped window and read nothing freed.
   The few DEFUNs that only ASK (`gowl-client-info', `gowl-client-pid',
   `gowl-client-destroyed-p') use this, because a hook on
   `client-removed' runs on Emacs's thread after the window may already
   be destroyed and still needs to know which window it was.  */
static GowlClient *
gowl_resolve_client_for_query (Lisp_Object client)
{
  GObject *obj = cmacs_gobject_unwrap (client);
  if (obj == NULL || !GOWL_IS_CLIENT (obj))
    error ("Not a GowlClient");
  return GOWL_CLIENT (obj);
}

#define GOWL_CHECK_RUNNING()                         \
  do { if (cmacs_gowl_compositor == NULL)            \
         error ("Gowl compositor not running"); }    \
  while (0)

/* Release the gowl lock taken at COUNT, THEN show TEXT in the echo
   area, and return VALUE.  TEXT is a g_malloc'd string, freed here.

   No Lisp runs under the gowl lock: the echo area means redisplay,
   which runs hooks, fontification and whatever else, and the
   compositor's dispatch thread is stopped for as long as any of it
   takes.  The DEFUNs that report something do it through here, so the
   report always comes after the release.  The name carries
   `unbind_to' on purpose: it is the call that ends the locked
   region, and the source guard
   (cmacs-gowl-test-scoped-lock-returns-unwind) looks for exactly
   that on every return.  */
static Lisp_Object
cmacs_gowl_unbind_to_and_message (specpdl_ref count, Lisp_Object value,
                                  gchar *text)
{
  value = unbind_to (count, value);
  if (text != NULL)
    {
      message ("%s", text);
      g_free (text);
    }
  return value;
}

/* The same for a DEFUN that reloaded the config: release the lock, then
   run `gowl-config-reloaded-hook'.  */
static Lisp_Object
cmacs_gowl_unbind_to_and_run_reloaded (specpdl_ref count, Lisp_Object value)
{
  value = unbind_to (count, value);
  cmacs_gowl_run_config_reloaded ();
  return value;
}

/* Take the gowl lock for the rest of this Lisp call, and return the
   specpdl mark to hand `unbind_to' on the way out.

   Every DEFUN here runs on Emacs's thread while the dispatch thread
   sits in `wl_event_loop_dispatch' holding this same lock, so reading
   the compositor's config -- or running a keybind, which is a whole
   compositor action -- has to be serialised against it.  Unserialised,
   a read racing `gowl-reload-config' or gowl's own reload keybind can
   land on a config that is being replaced out from under it.

   A plain lock/unlock pair will not do: most of these bodies signal
   ("No gowl config loaded", a key that will not parse, an unknown
   property), and `error' longjmps straight past the unlock.  That
   leaves the mutex held and wedges the dispatch thread on its next
   pass -- a frozen desktop, which is far worse than the race.
   Recording the unlock on the specpdl makes the release follow the
   signal out.  The mutex is recursive, so one of these nesting inside
   another -- or inside a caller that already locked -- is fine.  */
static specpdl_ref
cmacs_gowl_lock_scoped (void)
{
  specpdl_ref count = SPECPDL_INDEX ();

  /* Locked before the record, so the unwind can never run against a
     lock this call did not take.  */
  cmacs_gowl_lock ();
  record_unwind_protect_void (cmacs_gowl_unlock);

  /* And no debugger for the extent of the lock.  Emacs enters the
     debugger at the signal, BEFORE unwinding: with `debug-on-error'
     (or `debug-on-signal', or `debug-on-quit' and a C-g) set, an error
     signalled in here -- a bad argument, no config -- opened a
     recursive edit with the gowl lock still held, and the compositor,
     waiting on that lock, could no longer draw the debugger or take a
     key for it: a frozen session.  `inhibit-debugger' gates every one
     of those (maybe_call_debugger in eval.c), so binding it is enough;
     the error itself still reaches the caller.  The binding is
     unwound before the lock, so the debugger works again the moment
     the lock is released.  */
  specbind (Qinhibit_debugger, Qt);
  return count;
}


/* ── Compositor-level ESC escape-hatch ───��────────────────────────────
 *
 * Keyboard events for embedded clients travel through wlroots
 * on_kb_key, NOT through GDK.  The intercept callback fires in
 * the compositor dispatch thread before keys are forwarded to the
 * focused Wayland client.
 */

/* Return TRUE when keyboard focus currently sits on an embedded
   client — i.e. a press here would otherwise go to an embedded app.
   Identified by `gowl_client_get_embedded() == TRUE'. */
static gboolean
cmacs_gowl_focus_on_embed (GowlCompositor *comp)
{
  struct wlr_seat    *seat;
  struct wlr_surface *focused;
  GList              *clients, *l;

  seat = gowl_compositor_get_wlr_seat (comp);
  if (seat == NULL)
    return FALSE;
  focused = seat->keyboard_state.focused_surface;
  if (focused == NULL)
    return FALSE;

  clients = gowl_compositor_get_clients (comp);
  for (l = clients; l != NULL; l = l->next)
    {
      GowlClient *c = (GowlClient *) l->data;
      if (gowl_client_get_wlr_surface (c) == focused
          && gowl_client_get_embedded (c))
        return TRUE;
    }
  return FALSE;
}

/* Locate Emacs's own frame among the compositor's clients: the push
   target for a focus redirect, and where the keyboard goes back to.
   Called with the gowl lock held.

   By PID, as `gowl-emacs-client' does.  This used to take the first
   non-embedded client, but the client list is newest-first (gowl
   prepends on map and on zoom), so under `--gowl' that was whichever
   window mapped last -- Firefox, a terminal, a window on another tag
   -- and ESC or a prefix key in an embed sent C-x and everything
   typed after it into that application.  The compositor's focused
   client wins when it is one of our frames (raw seat moves to an
   embed leave gowl's bookkeeping on the frame that had focus), so
   with several frames the keyboard returns to the one it came from.
   NULL when nested: Emacs is no client of this compositor then.  */
static GowlClient *
cmacs_gowl_find_emacs_client (GowlCompositor *comp)
{
  GList *clients, *l;
  GowlClient *focused;
  pid_t self_pid;

  self_pid = getpid ();
  focused = gowl_compositor_get_focused_client (comp);
  if (focused != NULL && gowl_client_get_pid (focused) == self_pid
      && !gowl_client_get_embedded (focused))
    return focused;

  clients = gowl_compositor_get_clients (comp);
  for (l = clients; l != NULL; l = l->next)
    {
      GowlClient *c = (GowlClient *) l->data;
      if (gowl_client_get_pid (c) == self_pid
          && !gowl_client_get_embedded (c))
        return c;
    }
  return NULL;
}

/* Send wlr_seat_keyboard_notify_enter for the given GowlClient using
   the current keyboard modifier state.

   This deliberately bypasses gowl_compositor_focus_client() -- the
   whole point of the prefix-key redirect is to hand keys to Emacs
   without disturbing the compositor's own focus bookkeeping -- which
   means it also bypasses every guard that function applies.  So the
   one guard that must not be bypassed is re-checked here by hand: a
   keyboard-interactive layer surface (wofi and friends) holding an
   exclusive grab.

   Without this check the redirect races a launcher's map.  wofi maps,
   arrangelayers grants it the keyboard, and ~50 ms later
   `post-command-hook' -> `gowl-return-focus-to-embed' fires and takes
   the keyboard straight back to the embed.  wofi stays drawn, on top,
   covering the output -- and completely deaf: the user can neither
   type into it nor dismiss it, and cannot see that anything else is
   responding.  (Reported by Ben Doty, 2026-08-08.) */
static void
cmacs_gowl_wlr_focus_client (GowlCompositor *comp, GowlClient *target)
{
  struct wlr_seat     *seat;
  struct wlr_surface  *surf;
  struct wlr_keyboard *kb;

  seat = gowl_compositor_get_wlr_seat (comp);
  if (seat == NULL || target == NULL)
    return;

  if (cmacs_gowl_keyboard_is_grabbed ())
    return;
  surf = gowl_client_get_wlr_surface (target);
  if (surf == NULL)
    return;

  kb = wlr_seat_get_keyboard (seat);
  if (kb != NULL)
    wlr_seat_keyboard_notify_enter (seat, surf,
                                    kb->keycodes, kb->num_keycodes,
                                    &kb->modifiers);
  else
    wlr_seat_keyboard_notify_enter (seat, surf, NULL, 0, NULL);
}

/* Key intercept: called from on_kb_key() in the compositor dispatch
   thread before unhandled keys are forwarded to the focused client.
   Returns TRUE to consume, FALSE to let the key propagate.

   Strategy: if the installed GowlPrefixKeyPolicy matches the press,
   push a focus redirect on the seat (flipping focus to the Emacs
   client) and return FALSE so the key falls through to Emacs.  The
   matching pop happens via `gowl-return-focus-to-embed' called from
   Elisp's post-command-hook after the full prefix sequence is
   handled. */
static gboolean
cmacs_gowl_key_intercept (GowlCompositor *comp,
                           guint           modifiers,
                           guint           keysym,
                           guint           keycode,
                           gboolean        pressed,
                           gpointer        data)
{
  GowlPrefixKeyPolicy *policy;
  GowlClient          *emacs_target;
  GowlSeat            *seat_obj;
  gboolean             matched_prefix;
  gboolean             matched_sticky_esc;

  (void) data;

  if (!pressed)
    return FALSE;

  /* Already redirected — let keys flow to Emacs until pop. */
  if (cmacs_gowl_active_focus_token != NULL)
    return FALSE;

  /* Only act when keyboard focus is on an embedded client; otherwise
     the press already reaches Emacs naturally. */
  if (!cmacs_gowl_focus_on_embed (comp))
    return FALSE;

  /* Hardcoded sticky escape: plain ESC (no modifiers) always
     redirects focus to Emacs.  Mirrors the pre-Wave-1b ESC
     escape-hatch, minus the 200 ms timer.  C-ESC is handled as a
     regular prefix key so Emacs can bind it to a "send literal
     ESC to the embed" command. */
  matched_sticky_esc = (modifiers == 0 && keysym == XKB_KEY_Escape);

  matched_prefix = FALSE;
  if (!matched_sticky_esc)
    {
      policy = gowl_compositor_get_prefix_key_policy (comp);
      if (policy == NULL)
        return FALSE;  /* no policy installed -> standalone */
      matched_prefix = gowl_prefix_key_policy_is_prefix (
          policy, modifiers, keysym, keycode);
      if (!matched_prefix)
        return FALSE;
    }

  emacs_target = cmacs_gowl_find_emacs_client (comp);
  if (emacs_target == NULL)
    return FALSE;

  seat_obj = gowl_compositor_get_seat (comp);
  if (seat_obj == NULL)
    return FALSE;

  cmacs_gowl_active_focus_token = gowl_seat_push_focus_redirect (
      seat_obj, emacs_target,
      matched_sticky_esc
      ? GOWL_FOCUS_REASON_EXPLICIT
      : GOWL_FOCUS_REASON_PREFIX_KEY);
  cmacs_gowl_redirect_is_sticky = matched_sticky_esc;

  cmacs_gowl_wlr_focus_client (comp, emacs_target);

  /* Sticky ESC consumes the key — the user wanted to "escape"
     out of the embed, not trigger Emacs's keyboard-quit.  Prefix
     keys pass through so Emacs runs the matching command. */
  return matched_sticky_esc;
}

/* ── Module discovery ──────────────────────────────────────────────── */

/* Search for a gowl module .so by name.  Resolution order:
     0. $CMACS_GOWL_MODULE_DIR/<name>.so  (explicit override, e.g. set
        by `just run`/`just gowl` so local testing always uses the
        freshly-built modules instead of any system-installed copy);
     1. the in-tree dev build (<exe-dir>/../deps/gowl/build/<build-type>/...);
     2. the bundled libexec location (PATH_EXEC from epaths.h);
     3. the system install dir GOWL_MODULEDIR (where gowl's own
        `make install' lands modules, e.g. /usr/lib64/gowl/modules).
   Returns a newly allocated path or NULL if not found. */
static gchar *
cmacs_gowl_find_module (const gchar *name)
{
  g_autofree gchar *so_name = g_strdup_printf ("%s.so", name);
  g_autofree gchar *exe_path = NULL;
  g_autofree gchar *dev_path = NULL;
  const gchar *env_dir;

  /* 0. Explicit override: a single directory of module .so files.
     Wins over both the in-tree and installed locations so a local
     build is never shadowed by a system-installed gowl. */
  env_dir = g_getenv ("CMACS_GOWL_MODULE_DIR");
  if (env_dir != NULL && env_dir[0] != '\0')
    {
      g_autofree gchar *env_path =
        g_build_filename (env_dir, so_name, NULL);
      if (g_file_test (env_path, G_FILE_TEST_EXISTS))
        return g_steal_pointer (&env_path);
    }

  /* 1. In-tree, matching the dependency build linked into this executable. */
  exe_path = g_file_read_link ("/proc/self/exe", NULL);
  if (exe_path != NULL)
    {
      g_autofree gchar *bin_dir = g_path_get_dirname (exe_path);
      dev_path = g_build_filename (bin_dir, "..", "deps", "gowl",
                                   "build", CMACS_GOWL_BUILDTYPE, "modules",
                                   so_name, NULL);
      if (g_file_test (dev_path, G_FILE_TEST_EXISTS))
        return g_steal_pointer (&dev_path);
    }

  /* 2. Bundled install: PATH_EXEC/gowl-modules/<name>.so
     PATH_EXEC is archlibdir (e.g. /usr/libexec/emacs/31.0.50/x86_64-...) */
  {
    g_autofree gchar *inst_path =
      g_build_filename (PATH_EXEC, "gowl-modules", so_name, NULL);
    if (g_file_test (inst_path, G_FILE_TEST_EXISTS))
      return g_steal_pointer (&inst_path);
  }

  /* 3. System install dir: the compile-time GOWL_MODULEDIR, which is
     where gowl's own `make install' lands modules (MODULEDIR =
     LIBDIR/gowl/modules, e.g. /usr/lib64/gowl/modules).  This is what
     makes an installed cmacs find its modules without the env
     override -- gowl installs there, and the installed cmacs is
     compiled with this path baked in (see configure.ac, mirroring the
     podomation PODOMATION_MODULEDIR pattern). */
#ifdef GOWL_MODULEDIR
  {
    g_autofree gchar *sys_path =
      g_build_filename (GOWL_MODULEDIR, so_name, NULL);
    if (g_file_test (sys_path, G_FILE_TEST_EXISTS))
      return g_steal_pointer (&sys_path);
  }
#endif

  g_debug ("gowl: module '%s' not found", name);
  return NULL;
}

/* Search for a gowl helper BINARY by name -- `gowl-lock', and anything
   else gowl ships alongside the compositor.  The same resolution order
   as `cmacs_gowl_find_module', for the same reason: a development build
   must use the binary it was built with rather than whatever an older
   `make install' left on PATH.

     0. $CMACS_GOWL_TOOL_DIR/<name>   (explicit override)
     1. the in-tree dev build          (<exe-dir>/../deps/gowl/build/...)
     2. the bundled libexec location   (PATH_EXEC)
     3. PATH, which is where a system-installed gowl puts it.

   Returns a newly allocated path, or NULL when there is none -- which
   the caller must treat as "fall back", not as an error: the compositor
   still has its in-process lock handler.  */
static gchar *
cmacs_gowl_find_tool (const gchar *name)
{
  g_autofree gchar *exe_path = NULL;
  const gchar *env_dir;

  env_dir = g_getenv ("CMACS_GOWL_TOOL_DIR");
  if (env_dir != NULL && env_dir[0] != '\0')
    {
      g_autofree gchar *env_path = g_build_filename (env_dir, name, NULL);
      if (g_file_test (env_path, G_FILE_TEST_IS_EXECUTABLE))
        return g_steal_pointer (&env_path);
    }

  exe_path = g_file_read_link ("/proc/self/exe", NULL);
  if (exe_path != NULL)
    {
      g_autofree gchar *bin_dir = g_path_get_dirname (exe_path);
      g_autofree gchar *dev_path =
        g_build_filename (bin_dir, "..", "deps", "gowl", "build",
                          CMACS_GOWL_BUILDTYPE, name, NULL);
      if (g_file_test (dev_path, G_FILE_TEST_IS_EXECUTABLE))
        return g_steal_pointer (&dev_path);
    }

  {
    g_autofree gchar *inst_path = g_build_filename (PATH_EXEC, name, NULL);
    if (g_file_test (inst_path, G_FILE_TEST_IS_EXECUTABLE))
      return g_steal_pointer (&inst_path);
  }

  return g_find_program_in_path (name);
}

static gboolean cmacs_gowl_load_default_modules_into (GowlCompositor *comp,
                                                      GPtrArray *fresh,
                                                      GError **error);

/* Load required plugins before clients map, including pre-Lisp startup. */
gboolean
cmacs_gowl_load_default_modules (GowlCompositor *comp, GError **error)
{
  return cmacs_gowl_load_default_modules_into (comp, NULL, error);
}

/* As cmacs_gowl_load_default_modules, and when FRESH is non-NULL, add
   to it every module this call loaded and activated (borrowed
   pointers; the manager owns them).  `gowl-start' on a compositor that
   is already running uses that to give startup hooks to only the
   modules it added, not a second time to the ones --gowl started.  */
static gboolean
cmacs_gowl_load_default_modules_into (GowlCompositor *comp,
                                      GPtrArray *fresh, GError **error)
{
  /* The visual-effect plugins, all of which CMacs loads by default and
     standalone gowl leaves to the user's config.

     They coexist by design rather than by luck: gowl dispatches each
     scene-effect hook per event, so "cube" claims the reveal of a tag it
     is rotating to, "expo" claims one while the overview is up, "blur"
     claims nothing at all, and window geometry keeps reaching
     "animation" throughout.  Every one of them declines to load under a
     renderer whose GL context it cannot borrow, leaving the desktop
     exactly as it was without them. */
  const gchar *names[] = { "tile", "monocle", "tabbed", "float", "scrolling",
                           /* The rest of the catalogue.  Each is a few
                              hundred bytes of .so and registers one
                              layout; loading them is what makes
                              Super+Tab and `cmacs-gowl-set-layout'
                              able to offer them at all. */
                           "bstack", "deck", "grid", "mirrortile",
                           "columns", "centeredmaster", "fibonacci",
                           "animation", "cube", "expo", "switcher",
                           "magnifier", "blur",
                           /* The tag transitions besides the cube, each
                              its own module.  All loaded so Super+:
                              (and `random', its last stop) can tour
                              every one without a module load; only the
                              one `tag-transition' picks for a switch
                              draws, the rest stand down
                              (src/core/gowl-tag-transition.c in gowl),
                              and each costs nothing until picked. */
                           "slide", "fade", "zoom", "iris", "flip",
                           "pagecurl", "carousel", "sphere", "burn",
                           "ripple", "pixelate", "glitch", "melt",
                           "shatter", "explode", "implode",
                           /* The blur's alternative: the wallpaper
                              refracted through the window rather than
                              merely blurred behind it.  All four are
                              loaded on purpose.  They draw into the same
                              place in the same window's tree, so only one
                              of them draws at a time -- `window-backdrop'
                              picks which, and Super+" cycles it.  Loading
                              all of them is what makes that key instant
                              instead of a module load. */
                           "liquidglass",
                           /* The wallpaper seen through a moving water
                              surface.  Unlike the blur and the glass it
                              never settles -- it has a clock and a frame
                              rate -- so it holds an output awake while a
                              translucent window is on it. */
                           "liquidwater",
                           /* And the default: the wallpaper through a
                              window that has been left out in the rain.
                              Animated like the water and throttled the
                              same way.  The key steps rain, water, glass,
                              blur, off -- the two that move first, so one
                              press from here is the other one. */
                           "liquidrain",
                           /* And the three the same key reaches that are
                              not liquid at all: snow that settles on the
                              pane and melts off it, autumn leaves that
                              stick until the wind takes them, and a
                              glass of something carbonated.  Loaded for
                              the same reason as the rest -- Super+"
                              steps through eight looks now, and a look
                              that needs a module load first is not a
                              key press, it is a wait. */
                           "snow", "leaves", "fizz",
                           /* And the four newest, which share one host
                              (fx/gowl-fx-backdrop-host.c) rather than
                              carrying four more copies of it: a soap
                              film that drains and pops, a fire below
                              the window, a view from under water, and
                              an orb web strung with dew.  Loaded for
                              the reason the rest are -- Super+" steps
                              through fifteen looks now, and a look
                              that needs a module load first is not a
                              key press, it is a wait. */
                           "soapfilm", "embers", "submerged", "dew",
                           /* The one effect here that is not behind a
                              window: the whole screen on a cathode ray
                              tube.  Loaded so the last stop on the
                              Super+" tour works, and free until it is
                              reached -- `crt' is false by default and
                              the module holds no sheet, no texture and
                              no frame while it is. */
                           "crt",
                           /* A letter on every window, and pressing it
                              focuses that window -- tmux's `C-b q'.
                              Loaded by default because Super+q is bound
                              to it by default, and a key bound to a
                              module nobody loaded is a key that does
                              nothing.  Costs nothing until it is
                              pressed: no capture, no GL, no timer. */
                           "hints", "layout-indicator",
                           /* The look, and the two providers the bar and
                              the keybinds expect to be there.  These were
                              left to the user's config, which meant a
                              fresh cmacs --gowl had square corners, no
                              gaps, opaque windows, no window rules and no
                              dropdown terminal until somebody wrote elisp
                              to ask for them -- and the shipped bar
                              defaults could never show through, because a
                              config naming any widget list replaces them
                              wholesale. */
                           "alpha", "vanitygaps", "roundcorners",
                           "windowrules", "dropdown",
                           /* The dropdown's twin from the bottom edge: a
                              panel of windows that slides up over any
                              tag.  Super+s, Super+Alt+s and
                              Super+Ctrl+s reach it by name through
                              ipc_command, so without it those three keys
                              do nothing at all. */
                           "scratchpad",
                           /* The screenshot provider.  Without it the
                              bar's screenshot button falls back to grim
                              and slurp, which means no window capture
                              through the scene, no in-compositor
                              rubber band, and nothing on the clipboard
                              unless wl-clipboard happens to be
                              installed. */
                           "screenshot",
                           /* The centred level overlay the media keys
                              draw into.  Without it they fall back to
                              the echo area, which is a message rather
                              than something you can read at a glance. */
                           "osd",
                           /* The clipboard history store.  The bar
                              widget and cmacs both read what it keeps;
                              without it neither has anything to show. */
                           "clipboard",
                           /* The menu: one list of everything the
                              session can be told to do, on Super+Space.
                              Standalone gowl opts in through
                              modules.menu.enabled; here it is the
                              control surface a session without one has
                              nowhere to put -- no power menu, no
                              network picker, no way to find the layout
                              whose name you have forgotten. */
                           "menu",
                           /* The floating desktop: a workspace whose
                              windows all float, with title bars, a
                              dock and minimize.  Standalone gowl opts
                              in through modules.floatdesk.enabled;
                              here Super+w, Super+n and the `desktop'
                              entry of the layout cycle reach it, and a
                              key bound to a module nobody loaded does
                              nothing.  Loading it floats nothing: every
                              workspace tiles until one is switched. */
                           "floatdesk",
                           /* Text expansion: `;today' becomes the date,
                              in any window.  Standalone gowl opts in
                              through modules.gabbrev.enabled; here it is
                              always loaded, because its configuration
                              is Elisp (cmacs-gowl-gabbrev.el) and its
                              Lisp-backed variable types -- `elisp', and
                              the minibuffer pickers -- only mean
                              something with the module there to call
                              them.  Costs a hash lookup per keystroke;
                              typing into Emacs's own frames is left to
                              Emacs (the deny filter names this pid). */
                           "gabbrev",
                           /* Stickers: sticker-paste from the Super+space
                              menu.  Pastes through gabbrev's pipeline, so
                              it follows it here; an Emacs frame gets the
                              sticker through `insert-emacs', which
                              cmacs-gowl-stickers.el turns into an
                              inline image.  Its rules are Elisp
                              (cmacs-gowl-stickers-*). */
                           "stickers",
                           /* Emoji: emoji-insert from the Super+space
                              menu (`:fire').  Types through gabbrev
                              too; an Emacs frame gets the text through
                              `insert-emacs', inserted at point by
                              cmacs-gowl-emoji.el, whose variables
                              (cmacs-gowl-emoji-*) are its settings. */
                           "emoji" };
  GowlModuleManager *mgr = gowl_compositor_get_module_manager (comp);
  guint i;
  for (i = 0; i < G_N_ELEMENTS (names); i++)
    {
      GowlModule *mod = gowl_module_manager_find_module (mgr, names[i]);
      g_autofree gchar *path = NULL;
      if (mod == NULL)
        {
          path = cmacs_gowl_find_module (names[i]);
          if (path == NULL)
            {
              g_set_error (error, G_FILE_ERROR, G_FILE_ERROR_NOENT,
                           "Required Gowl module %s not found; rebuild bundled modules", names[i]);
              return FALSE;
            }
          if (!gowl_module_manager_load_module (mgr, path, error)) return FALSE;
          mod = gowl_module_manager_find_module (mgr, names[i]);
          if (mod == NULL || !gowl_module_activate (mod))
            {
              g_set_error (error, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                           "Failed to activate Gowl module %s", names[i]);
              return FALSE;
            }
          if (fresh != NULL)
            g_ptr_array_add (fresh, mod);
        }
    }
  gowl_layout_adopt_providers (comp);
  return TRUE;
}

/* ══════════════════════════════════════════════════════════════════════
 * COMPOSITOR LIFECYCLE
 * ══════════════════════════════════════════════════════════════════════ */

/* Keep the hosting Emacs process alive when users close a run of windows.
   Compare peer credentials, not app-id/title: unrelated Emacs processes
   remain ordinary closable clients. This callback runs under the Gowl lock. */
static gboolean
cmacs_gowl_protect_session_close (GowlCompositor *compositor,
                                  GowlClient *client, gpointer data)
{
  if (gowl_client_get_pid (client) != getpid ())
    return FALSE;

  GowlMonitor *monitor = gowl_client_get_monitor (client);
  if (monitor != NULL)
    g_signal_emit_by_name (compositor, "toast-requested", monitor,
                          "Can't close CMacs: it owns this session");
  return TRUE;
}

void
cmacs_gowl_install_close_protection (GowlCompositor *compositor)
{
  g_signal_connect (compositor, "client-close-request",
                    G_CALLBACK (cmacs_gowl_protect_session_close), NULL);
}

/* ── What the compositor takes with it ───────────────────────────────
 *
 * gowl's compositor only borrows its config and its module manager:
 * gowl_compositor_set_config and gowl_compositor_set_module_manager
 * take no reference.  Standalone gowl's main() owns both and releases
 * them after the compositor, which still uses them while it is
 * finalized -- a monitor's teardown reaches the wallpaper module
 * through the manager, and the recording keys' notify handler comes
 * off the config.  Until this, cmacs released neither: every
 * `gowl-stop' leaked both, and the next `gowl-start' made a second set
 * of modules beside the first.
 *
 * cmacs hands its references to the compositor instead, as object
 * data.  GObject releases object data at the very end of finalization,
 * after the compositor's own teardown, so the order is main()'s --
 * compositor, module manager (whose dispose deactivates every module),
 * config -- and it holds whenever the compositor goes.  That is not
 * always inside `gowl-stop': `gowl-compositor' gives Lisp a strong
 * reference, and a wrapper that has not been collected yet keeps the
 * compositor alive until the next garbage collection.  Releasing the
 * manager and the config in `gowl-stop' regardless would leave that
 * compositor to be finalized against freed memory.  */

#define CMACS_GOWL_OWNED_KEY "cmacs-gowl-owned"

struct cmacs_gowl_owned
{
  GowlModuleManager *manager;
  GowlConfig *config;
};

static void
cmacs_gowl_owned_free (gpointer data)
{
  struct cmacs_gowl_owned *owned = data;

  /* The manager before the config, in main()'s order.  */
  g_clear_object (&owned->manager);
  g_clear_object (&owned->config);
  g_free (owned);
}

/* The GC finalizer's release of a wrapped GObject (see
   cmacs_gobject_release_hook).  After an unplug, Lisp wrappers -- the
   monitor hook bridges, any `gowl-list-monitors' result -- hold the
   last references to the GowlMonitor, so its dispose and finalize ran
   in GC on Emacs's thread with no lock: weak pointers cleared and
   fields freed while the dispatch thread could be reading them (the
   menu module's monitor, tabbed's).  A gowl object is released under
   the gowl lock while a compositor is running; anything else, and
   anything once the compositor is gone, as before.  Never on the
   dispatch thread, which holds the lock already and does not GC.  */
static void
cmacs_gowl_release_gobject (GObject *obj)
{
  if (cmacs_gowl_compositor != NULL && !cmacs_gowl_on_dispatch_thread
      && g_str_has_prefix (G_OBJECT_TYPE_NAME (obj), "Gowl"))
    {
      cmacs_gowl_lock ();
      g_object_unref (obj);
      cmacs_gowl_unlock ();
    }
  else
    g_object_unref (obj);
}

/* ── What Lisp put in the config, and a config that changes ──────────
 *
 * Every keybind and window rule cmacs installs lives in gowl's config
 * object, beside the ones a gowl.yaml declares.  A reload used to lose
 * them: gowl's own `reload-config' action swaps in a new config read
 * from the file alone, so with no file every Super key stopped working,
 * the reload key included, and with one the binds became the file's.
 *
 * So what Lisp adds is recorded here as well, in a config object that
 * is never given to a compositor (it is a container that already knows
 * how to copy and free these entries), and is put back on top of
 * whatever a reload brings in.  Replaying keeps the meaning a session
 * start has: the file first, then Lisp.
 *
 * All of it belongs to one compositor and is used only under the gowl
 * lock; cmacs_gowl_forget_compositor_state drops it.  */

struct cmacs_gowl_unbound
{
  guint modifiers;
  guint keysym;
};

static GowlConfig *cmacs_gowl_lisp_config;
static GArray *cmacs_gowl_lisp_unbound; /* struct cmacs_gowl_unbound */
static gboolean cmacs_gowl_lisp_cleared_keybinds;
static gboolean cmacs_gowl_lisp_cleared_rules;

static GowlConfig *
cmacs_gowl_lisp_record (void)
{
  if (cmacs_gowl_lisp_config == NULL)
    {
      cmacs_gowl_lisp_config = gowl_config_new ();
      cmacs_gowl_lisp_unbound
        = g_array_new (FALSE, FALSE, sizeof (struct cmacs_gowl_unbound));
    }
  return cmacs_gowl_lisp_config;
}

/* Lisp removed every bind of a key, wherever it came from.  */
static void
cmacs_gowl_record_unbind (guint modifiers, guint keysym)
{
  struct cmacs_gowl_unbound key;
  guint i;

  gowl_config_remove_keybind (cmacs_gowl_lisp_record (), modifiers, keysym);
  for (i = 0; i < cmacs_gowl_lisp_unbound->len; i++)
    {
      struct cmacs_gowl_unbound *u
        = &g_array_index (cmacs_gowl_lisp_unbound,
                          struct cmacs_gowl_unbound, i);

      if (u->modifiers == modifiers && u->keysym == keysym)
        return;
    }
  key.modifiers = modifiers;
  key.keysym = keysym;
  g_array_append_val (cmacs_gowl_lisp_unbound, key);
}

static void
cmacs_gowl_forget_lisp_record (void)
{
  g_clear_object (&cmacs_gowl_lisp_config);
  if (cmacs_gowl_lisp_unbound != NULL)
    g_array_free (cmacs_gowl_lisp_unbound, TRUE);
  cmacs_gowl_lisp_unbound = NULL;
  cmacs_gowl_lisp_cleared_keybinds = FALSE;
  cmacs_gowl_lisp_cleared_rules = FALSE;
}

/* A compiled gowl config.c is cmacs's to keep across a reload too: only
   --gowl's main() evaluates it, and only once.  N_BINDS and N_RULES are
   how many CONFIG held before it ran; what follows them is recorded.  */
void
cmacs_gowl_record_c_config (GowlConfig *config, guint n_binds, guint n_rules)
{
  GArray *binds = gowl_config_get_keybinds (config);
  GPtrArray *rules = gowl_config_get_rules (config);
  guint i;

  for (i = n_binds; binds != NULL && i < binds->len; i++)
    {
      GowlKeybindEntry *kb = &g_array_index (binds, GowlKeybindEntry, i);

      gowl_config_add_keybind_ex (cmacs_gowl_lisp_record (), kb->modifiers,
                                  kb->keysym, kb->action, kb->arg, kb->desc,
                                  kb->mode, kb->flags);
    }
  for (i = n_rules; rules != NULL && i < rules->len; i++)
    gowl_config_add_rule_entry (cmacs_gowl_lisp_record (),
                                g_ptr_array_index (rules, i));
}

/* Put Lisp's binds and rules on top of the ones CONFIG got from a file.
   CONFIG must not hold them already.  gowl runs the first bind that
   matches, so a bind of the same key in the same mode goes first.  */
static void
cmacs_gowl_reassert_lisp_config (GowlConfig *config)
{
  GArray *binds, *mine;
  GPtrArray *rules;
  guint i, j;

  if (cmacs_gowl_lisp_config == NULL)
    return;

  if (cmacs_gowl_lisp_cleared_keybinds)
    gowl_config_clear_keybinds (config);
  for (i = 0; i < cmacs_gowl_lisp_unbound->len; i++)
    {
      struct cmacs_gowl_unbound *u
        = &g_array_index (cmacs_gowl_lisp_unbound,
                          struct cmacs_gowl_unbound, i);

      gowl_config_remove_keybind (config, u->modifiers, u->keysym);
    }

  binds = gowl_config_get_keybinds (config);
  mine = gowl_config_get_keybinds (cmacs_gowl_lisp_config);
  for (i = 0; i < mine->len; i++)
    {
      GowlKeybindEntry *kb = &g_array_index (mine, GowlKeybindEntry, i);

      for (j = binds->len; j > 0; j--)
        {
          GowlKeybindEntry *old
            = &g_array_index (binds, GowlKeybindEntry, j - 1);

          if (old->modifiers == kb->modifiers && old->keysym == kb->keysym
              && g_strcmp0 (old->mode, kb->mode) == 0)
            g_array_remove_index (binds, j - 1);
        }
    }
  for (i = 0; i < mine->len; i++)
    {
      GowlKeybindEntry *kb = &g_array_index (mine, GowlKeybindEntry, i);

      gowl_config_add_keybind_ex (config, kb->modifiers, kb->keysym,
                                  kb->action, kb->arg, kb->desc, kb->mode,
                                  kb->flags);
    }

  if (cmacs_gowl_lisp_cleared_rules)
    gowl_config_clear_rules (config);
  rules = gowl_config_get_rules (cmacs_gowl_lisp_config);
  for (i = 0; i < rules->len; i++)
    gowl_config_add_rule_entry (config, g_ptr_array_index (rules, i));
}

/* `gowl-config-reloaded-hook' for a reload that did not come from a
   DEFUN: one idle on Emacs's thread however many arrive before it runs.
   PENDING is the work, QUEUED the source; a DEFUN that ran the hook
   itself takes the work away and leaves the source to find none.  */
static gint cmacs_gowl_reload_pending;
static gint cmacs_gowl_reload_queued;

static gboolean
cmacs_gowl_config_reloaded_idle (gpointer data)
{
  GError *err = NULL;
  gchar *result;

  (void) data;
  g_atomic_int_set (&cmacs_gowl_reload_queued, 0);
  if (!g_atomic_int_compare_and_exchange (&cmacs_gowl_reload_pending, 1, 0)
      || cmacs_gowl_compositor == NULL)
    return G_SOURCE_REMOVE;

  result = cmacs_dispatch_eval ("(run-hooks 'gowl-config-reloaded-hook)",
                                &err);
  if (result == NULL)
    g_warning ("gowl-config-reloaded-hook failed: %s",
               err != NULL ? err->message : "unknown error");
  g_clear_error (&err);
  g_free (result);
  return G_SOURCE_REMOVE;
}

/* Safe from any thread, and with the gowl lock held.  */
static void
cmacs_gowl_queue_config_reloaded (void)
{
  g_atomic_int_set (&cmacs_gowl_reload_pending, 1);
  if (g_atomic_int_compare_and_exchange (&cmacs_gowl_reload_queued, 0, 1))
    g_idle_add (cmacs_gowl_config_reloaded_idle, NULL);
}

/* The same, now, for a DEFUN that has released the lock.  Under a
   caller's lock (an Elisp layout) Lisp must not run: queue it.  */
static void
cmacs_gowl_run_config_reloaded (void)
{
  if (cmacs_gowl_lock_depth > 0)
    {
      cmacs_gowl_queue_config_reloaded ();
      return;
    }
  g_atomic_int_set (&cmacs_gowl_reload_pending, 0);
  /* Not safe_run_hooks: that takes a function which fails once off the
     hook, and the next reload would lose cmacs's options.  */
  cmacs_dispatch_safe_call1 (Vrun_hooks, Qgowl_config_reloaded_hook);
}

/* A file was loaded into a config a compositor is using -- also by code
   that is not in this file (the RPC reload in cmacs-eval-dispatch.c,
   gowl's MCP module).  */
static void
cmacs_gowl_on_config_reloaded (GowlConfig *config, gpointer data)
{
  (void) config;
  (void) data;
  cmacs_gowl_queue_config_reloaded ();
}

#define CMACS_GOWL_WATCHED_KEY "cmacs-gowl-watched"

/* Mark CONFIG as one cmacs has dealt with, and hear when a file is
   loaded into it.  FALSE when that was done before.  The mark is on the
   object, not a remembered pointer: a config allocated where a released
   one was would pass for it.  */
static gboolean
cmacs_gowl_watch_config (GowlConfig *config)
{
  if (g_object_get_data (G_OBJECT (config), CMACS_GOWL_WATCHED_KEY) != NULL)
    return FALSE;
  g_object_set_data (G_OBJECT (config), CMACS_GOWL_WATCHED_KEY,
                     GINT_TO_POINTER (1));
  g_signal_connect (config, "reloaded",
                    G_CALLBACK (cmacs_gowl_on_config_reloaded), NULL);
  return TRUE;
}

/* Point a `lock-command' that names a bare gowl-lock -- gowl's default,
   or one with options after it -- at the gowl-lock this build ships
   with.  The bare name works only when one is on PATH: true for an
   installed cmacs, false for a tree built in place and for an install
   of cmacs alone, which puts it in the libexec directory.  Any other
   program is left as it is.

   With none anywhere, the default becomes the empty command, which is
   how the compositor is told to use the screenlock module.  */
static void
cmacs_gowl_resolve_lock_command (GowlConfig *config)
{
  static const char name[] = "gowl-lock";
  const gchar *cmd = gowl_config_get_lock_command (config);
  g_autofree gchar *rest = NULL;
  g_autofree gchar *bin = NULL;

  if (cmd == NULL || !g_str_has_prefix (cmd, name))
    return;
  if (cmd[sizeof name - 1] != '\0' && cmd[sizeof name - 1] != ' ')
    return;
  /* A copy: the setter frees what CMD points into.  */
  rest = g_strdup (cmd + sizeof name - 1);

  bin = cmacs_gowl_find_tool (name);
  if (bin != NULL)
    {
      /* The compositor parses this as a shell does.  Quoted only when
         it has to be, so `gowl-lock-command' reads as a plain path.  */
      g_autofree gchar *word
        = strpbrk (bin, " \t\n'\"\\$`;&|<>()*?[]#~") != NULL
          ? g_shell_quote (bin) : g_strdup (bin);
      g_autofree gchar *full = g_strconcat (word, rest, NULL);

      gowl_config_set_lock_command (config, full);
    }
  else if (rest[0] == '\0')
    {
      gowl_config_set_lock_command (config, "");
      g_debug ("gowl: no gowl-lock binary; locking falls back to the "
               "screenlock module");
    }
}

/* Take up the config COMP is using, if gowl put it there itself.  On
   whichever thread ran the reload, which holds the gowl lock already;
   it is recursive.  */
static void
cmacs_gowl_adopt_config (GowlCompositor *comp)
{
  GowlConfig *config;

  cmacs_gowl_lock ();
  config = gowl_compositor_get_config (comp);
  if (config != NULL && cmacs_gowl_watch_config (config))
    {
      cmacs_gowl_resolve_lock_command (config);
      cmacs_gowl_reassert_lisp_config (config);
      cmacs_gowl_queue_config_reloaded ();
    }
  cmacs_gowl_unlock ();
}

/* Hand cmacs's references to COMP's config and module manager over to
   COMP, once both are set.  Both launch paths call this: `gowl-start',
   and the --gowl branch of main() in emacs.c.  A second call does
   nothing.  */
void
cmacs_gowl_hand_over_config_and_modules (GowlCompositor *comp)
{
  struct cmacs_gowl_owned *owned;

  /* Both launch paths come through here, so this is where gowl
     objects start being released under the lock.  */
  cmacs_gobject_release_hook = cmacs_gowl_release_gobject;

  if (g_object_get_data (G_OBJECT (comp), CMACS_GOWL_OWNED_KEY) != NULL)
    return;

  owned = g_new0 (struct cmacs_gowl_owned, 1);
  /* Both launch paths call this before the dispatch thread exists,
     but `cmacs_gowl_replace_config' calls it with the thread running,
     and it is asking the compositor what it is holding right now.  */
  cmacs_gowl_lock ();
  owned->manager = gowl_compositor_get_module_manager (comp);
  owned->config = gowl_compositor_get_config (comp);
  if (owned->config != NULL)
    cmacs_gowl_watch_config (owned->config);
  cmacs_gowl_unlock ();
  g_object_set_data_full (G_OBJECT (comp), CMACS_GOWL_OWNED_KEY, owned,
                          cmacs_gowl_owned_free);
}

/* Give COMP CONFIG in place of the config it has, and release the one
   cmacs gave it before.  That is usually the same config; after gowl's
   own reload keybind, the compositor is using one it made itself,
   which it releases itself.  The compositor moves its notify handler
   to CONFIG, and every other reader, in gowl and in cmacs, asks the
   compositor for its config each time instead of keeping the pointer;
   a Lisp wrapper of the old one holds a reference of its own.  So once
   the swap is done, nothing reaches the released config through the
   compositor.  The swap runs under the gowl lock, which the dispatch
   thread holds while it dispatches, so no compositor callback is half
   way through reading it.  Until this, every reset leaked a whole
   config, about 4 kB.  */
static void
cmacs_gowl_replace_config (GowlCompositor *comp, GowlConfig *config)
{
  struct cmacs_gowl_owned *owned;
  GowlConfig *old;

  cmacs_gowl_hand_over_config_and_modules (comp);
  owned = g_object_get_data (G_OBJECT (comp), CMACS_GOWL_OWNED_KEY);

  cmacs_gowl_lock ();
  old = owned->config;
  /* Before the compositor has it: gowl leaves a key mode the new
     config declares no bind for, and the modes may be Lisp's.  */
  cmacs_gowl_watch_config (config);
  cmacs_gowl_resolve_lock_command (config);
  cmacs_gowl_reassert_lisp_config (config);
  gowl_compositor_set_config (comp, config);
  owned->config = config;
  /* A compiled C config resolves `gowl_config' against this process. */
  if (gowl_config == old)
    gowl_config = config;
  cmacs_gowl_unlock ();

  g_clear_object (&old);
}

/* Read gowl.yaml from its search path into the running config, as a
   session start does: the file first, what Lisp added on top.  *READ
   says whether a file was let in at all: the
   `evaluate-gowl-config-with-cmacs' gate, in the running config or in
   the file, keeps it out here exactly as it does at start.  FALSE with
   ERROR set, and nothing changed, when the file does not parse.

   Takes the gowl lock itself; signals nothing.  Runs no Lisp: the load
   emits the config's "reloaded", which queues
   `gowl-config-reloaded-hook'.  */
gboolean
cmacs_gowl_reload_from_search_path (gboolean *read, GError **error)
{
  GowlCompositor *comp;
  GowlConfig *config;
  gboolean ok = TRUE;

  *read = FALSE;
  cmacs_gowl_lock ();
  comp = cmacs_gowl_compositor;
  config = comp != NULL ? gowl_compositor_get_config (comp) : NULL;
  if (config == NULL)
    {
      g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_NOT_INITIALIZED,
                           "No gowl config");
      cmacs_gowl_unlock ();
      return FALSE;
    }

  if (gowl_config_get_evaluate_gowl_config_with_cmacs (config))
    {
      /* A trial read first.  It is where the file's own gate is seen
         before it has done anything, and what leaves the running
         config whole when the file is broken.  */
      GowlConfig *trial = gowl_config_new ();

      ok = gowl_config_load_yaml_from_search_path (trial, error);
      if (ok && gowl_config_get_evaluate_gowl_config_with_cmacs (trial))
        {
          /* A load appends binds and rules.  Without this each reload
             added the file's again, and a bind edited in the file lost
             to its own old version.  */
          gowl_config_clear_keybinds (config);
          gowl_config_clear_rules (config);
          ok = gowl_config_load_yaml_from_search_path (config, error);
          cmacs_gowl_reassert_lisp_config (config);
          *read = ok;
        }
      g_object_unref (trial);
    }

  if (*read)
    {
      GowlIdleManager *idle = gowl_compositor_get_idle_manager (comp);
      GList *l;

      /* What gowl's own reload applies after it has read the file.  */
      cmacs_gowl_resolve_lock_command (config);
      if (!gowl_compositor_key_mode_is_declared (
            comp, gowl_compositor_get_key_mode (comp)))
        gowl_compositor_set_key_mode (comp, NULL);
      if (idle != NULL)
        {
          gowl_idle_manager_set_timeout (
            idle, gowl_config_get_idle_timeout (config));
          gowl_idle_manager_set_dpms_timeout (
            idle, gowl_config_get_dpms_timeout (config));
        }
      gowl_compositor_apply_keymap (comp);
      gowl_compositor_apply_input_config (comp);
      gowl_compositor_input_remap_reevaluate (comp);
      gowl_compositor_apply_lock_config (comp);
      gowl_compositor_apply_monitor_configs (comp);
      for (l = gowl_compositor_get_monitors (comp); l != NULL; l = l->next)
        gowl_compositor_arrange (comp, GOWL_MONITOR (l->data));
    }
  cmacs_gowl_unlock ();
  return ok;
}

/* Get the in-process lock ready before anything asks for it.  gowl's own
   lock routes -- the lock key, `gowl-msg lock', a suspend, the idle
   timer -- know nothing of cmacs: with an empty lock command, or one
   that does not start, they hand the lock to a loaded lock handler, and
   with none loaded they did nothing at all.  Defined with `gowl-lock'.  */
static void cmacs_gowl_prepare_lock (void);

/* cmacs's own state that belongs to one compositor.  None of it may
   outlive `gowl-stop', because the next `gowl-start' makes another
   compositor: stale clipboard handler ids made `gowl-clipboard-watch'
   report "already watching" and connect nothing, and the focus token
   names a redirect on a seat that goes with the compositor.  Called
   while the compositor is still alive, so the clipboard handlers come
   off its seat instead of being left to die with it.  */
static void
cmacs_gowl_forget_compositor_state (void)
{
  GowlSeat *seat;

  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    {
      if (cmacs_clipboard_handler_id != 0)
        g_signal_handler_disconnect (seat, cmacs_clipboard_handler_id);
      if (cmacs_psel_handler_id != 0)
        g_signal_handler_disconnect (seat, cmacs_psel_handler_id);
    }
  cmacs_clipboard_handler_id = 0;
  cmacs_psel_handler_id = 0;

  cmacs_gowl_pointer_history_forget ();
  cmacs_gowl_textfield_forget ();
  cmacs_gowl_selection_forget ();
  /* The token names a redirect on a seat that goes with the
     compositor; it is freed with it rather than popped.  */
  gowl_focus_token_free (cmacs_gowl_active_focus_token);
  cmacs_gowl_active_focus_token = NULL;
  cmacs_gowl_redirect_is_sticky = FALSE;
  cmacs_embed_pending_count = 0;
  cmacs_embed_pending_deadline = 0;

  /* Nested: the shortcut inhibitors live on this compositor's
     connection to the parent, and the next start must make its own.  */
  cmacs_gowl_forget_parent_shortcuts ();

  /* So the next compositor gets its D-Bus signals and the focus-token
     watch, even if it lands at this one's address.  */
  cmacs_gowl_signals_connected_for = NULL;

  /* What Lisp added to this compositor's config, and a reload hook
     still queued for it.  */
  cmacs_gowl_forget_lisp_record ();
  g_atomic_int_set (&cmacs_gowl_reload_pending, 0);

  /* Pushed to modules that go with this compositor: the next one was
     never given them, so the info functions must not report them.  */
  g_clear_pointer (&cmacs_wallpaper_path, g_free);
  g_clear_pointer (&cmacs_wallpaper_mode, g_free);
  cmacs_alpha_focused = CMACS_GOWL_ALPHA_FOCUSED;
  cmacs_alpha_unfocused = CMACS_GOWL_ALPHA_UNFOCUSED;

  /* What a compiled C config resolves against this process names the
     running compositor, and there is about to be none.  */
  gowl_compositor = NULL;
  gowl_config = NULL;
}

/* ── Is another compositor already running? ──────────────────────────
 *
 * The answer picks the wlroots backend: a live parent Wayland session
 * means the `wayland' backend and we become a window inside it; no
 * parent means DRM + libinput and we take the seat.  It also decides,
 * inside gowl_compositor_start, whether we own the systemd user session
 * (gowl_systemd_should_manage_session reads WAYLAND_DISPLAY and DISPLAY
 * for exactly that).  Both readings are wrong if the evidence is stale.
 *
 * And it goes stale routinely.  A socket file in $XDG_RUNTIME_DIR is
 * removed by libwayland only in wl_display_destroy(), which `emacs
 * --gowl' never reaches -- Emacs exits through exit() with the
 * compositor still alive -- so every cmacs logout leaves its own
 * wayland-N behind for the rest of the boot.  The variables leak the
 * same way: gowl imports WAYLAND_DISPLAY and DISPLAY into the systemd
 * user manager at session start and nothing unsets them at session end.
 *
 * The bug that came of it: log out of a cmacs session, and the NEXT
 * login found the leftover socket, declared itself nested, forced
 * WLR_BACKENDS=wayland, and could not connect to a socket with nothing
 * behind it.  The session died before drawing anything, dropping the
 * user back at GDM with no message anywhere.  Logging into GNOME and
 * out again appeared to fix it, because mutter's clean shutdown removes
 * its socket -- so the workaround was to log into a desktop you did not
 * want in order to be allowed into the one you did.
 *
 * The policy lives in gowl (gowl_wayland_detect_parent_session), where
 * it is unit-tested, because the direction it errs in matters more than
 * the answer: a probe that cannot reach a verdict must resolve to
 * "there is a parent".  Getting that backwards inside a GNOME session
 * would make gowl believe it owns the seat and stop
 * graphical-session.target on the way out, which is GNOME's, and which
 * ends the user's whole desktop.  Only the wlroots backend hint is
 * cmacs's to add.  */

gboolean
cmacs_gowl_detect_nested (void)
{
  gboolean nested = gowl_wayland_detect_parent_session ();

  if (nested)
    setenv ("WLR_BACKENDS", "wayland", 0);

  return nested;
}

/* `gowl-start' on a compositor that is already running -- started
   early by --gowl, or by an earlier call.  Load whatever of the
   default set and the wallpaper is not loaded yet, give startup hooks
   to exactly those, and make sure the dispatch thread runs.
   Everything already loaded -- which after --gowl is nearly all of it
   -- is left alone: re-dispatching startup to a module that has
   started, or loading a second wallpaper instance beside the first,
   is what calling `gowl-start' twice used to do.  */
static Lisp_Object
cmacs_gowl_attach_running (void)
{
  GError *err = NULL;
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GPtrArray *fresh = g_ptr_array_new ();
  GowlModuleManager *mgr;
  guint i;

  if (!cmacs_gowl_load_default_modules_into (cmacs_gowl_compositor,
                                             fresh, &err))
    {
      /* Copied out and freed before the signal: a longjmp runs no
         cleanup.  */
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      g_ptr_array_unref (fresh);
      xsignal1 (Qgowl_error, msg);
    }

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr != NULL
      && gowl_module_manager_find_module (mgr, "wallpaper") == NULL)
    {
      gchar *wallpaper_so = cmacs_gowl_find_module ("wallpaper");

      if (wallpaper_so != NULL)
        {
          GError *mod_err = NULL;

          if (!gowl_module_manager_load_module (mgr, wallpaper_so,
                                                &mod_err))
            {
              g_warning ("gowl: failed to load wallpaper module: %s",
                         mod_err != NULL ? mod_err->message : "?");
              g_clear_error (&mod_err);
            }
          else
            {
              GowlModule *mod
                = gowl_module_manager_find_module (mgr, "wallpaper");

              if (mod != NULL && gowl_module_activate (mod))
                g_ptr_array_add (fresh, mod);
            }
          g_free (wallpaper_so);
        }
    }

  /* Startup, to the newcomers only.  The compositor is already
     running, so this is the same point in their life the early
     path's dispatch was for the others.  */
  for (i = 0; i < fresh->len; i++)
    {
      GowlModule *mod = g_ptr_array_index (fresh, i);

      if (GOWL_IS_STARTUP_HANDLER (mod) && gowl_module_get_is_active (mod))
        gowl_startup_handler_on_startup (GOWL_STARTUP_HANDLER (mod),
                                         cmacs_gowl_compositor);
    }
  g_ptr_array_unref (fresh);

  gowl_compositor_set_key_intercept (cmacs_gowl_compositor,
                                     cmacs_gowl_key_intercept,
                                     NULL);
  /* A clipboard watch asked for before this compositor ran.  */
  cmacs_gowl_clipboard_rearm ();
  cmacs_gowl_prepare_lock ();

  /* Starting the thread under the lock is fine: it only waits for
     the lock before its first dispatch.  */
  cmacs_gowl_start_thread ();
  return unbind_to (count, Qt);
}

DEFUN ("gowl-start", Fgowl_start, Sgowl_start, 0, 0, 0,
       doc: /* Create and start the gowl Wayland compositor.
Returns non-nil on success.

When a compositor is already running -- started early by `--gowl', or
by an earlier call -- this does not start another and does not signal.
It loads whichever of the default modules and the wallpaper module are
not loaded yet, runs the startup hook of those modules only, and makes
sure the dispatch thread is running.  Calling it again is therefore
harmless: nothing already loaded is loaded or started twice.  */)
  (void)
{
  GError *err = NULL;

  /* Already running (the --gowl early start, or an earlier call):
     attach instead of starting another.  */
  if (cmacs_gowl_compositor != NULL)
    return cmacs_gowl_attach_running ();

  /* If running inside an existing Wayland session, tell wlroots to use
     the nested Wayland backend rather than trying DRM/libseat.  The
     probe ignores dead sockets and dead display names (see
     cmacs_gowl_detect_nested); GDK is consulted only after it, because
     a GdkDisplay that is already connected is proof of a parent even
     when nothing in the environment names one -- some terminals do not
     propagate WAYLAND_DISPLAY. */
  if (!cmacs_gowl_detect_nested ())
    {
#if defined (HAVE_PGTK) && defined (GDK_WINDOWING_WAYLAND)
      GdkDisplay *gdk_dpy = gdk_display_get_default ();

      if (gdk_dpy != NULL && GDK_IS_WAYLAND_DISPLAY (gdk_dpy))
        {
          /* wlroots needs WAYLAND_DISPLAY to connect; recover the
             socket name from the display GDK is already talking to. */
          const gchar *name = gdk_display_get_name (gdk_dpy);

          if (name != NULL)
            setenv ("WAYLAND_DISPLAY", name, 0);
          setenv ("WLR_BACKENDS", "wayland", 0);
        }
#endif
    }

  cmacs_gowl_compositor = gowl_compositor_new ();
  if (cmacs_gowl_compositor == NULL)
    xsignal1 (Qgowl_error,
              build_string ("Failed to create GowlCompositor"));

  cmacs_gowl_install_close_protection (cmacs_gowl_compositor);

  /* Create a default config.  Do NOT load ~/.config/gowl/config.yaml
     or any search-path config — when embedded, the application (cmacs)
     owns all configuration via Elisp / GI.  gowl_config_new() provides
     sane defaults; adjust at runtime with (gobject-set (gowl-config-object) ...)
     or (gowl-reload-config "/path/to/config.yaml").

     The compositor only borrows it.  cmacs's reference is handed to the
     compositor below, with the module manager's, so both go when it
     does (cmacs_gowl_hand_over_config_and_modules).  */
  {
    GowlConfig *config = gowl_config_new ();

    cmacs_gowl_resolve_lock_command (config);
    gowl_compositor_set_config (cmacs_gowl_compositor, config);
  }

  /* Load modules.  Same ownership rule as config above. */
  {
    GowlModuleManager *mgr = gowl_module_manager_new ();

    /* Load the bundled wallpaper module. */
    {
      g_autofree gchar *wallpaper_so = cmacs_gowl_find_module ("wallpaper");
      if (wallpaper_so != NULL)
        {
          g_autoptr (GError) mod_err = NULL;
          if (!gowl_module_manager_load_module (mgr, wallpaper_so, &mod_err))
            g_warning ("gowl: failed to load wallpaper module: %s",
                       mod_err->message);
        }
    }

    gowl_module_manager_activate_all (mgr);
    gowl_compositor_set_module_manager (cmacs_gowl_compositor, mgr);
  }
  cmacs_gowl_hand_over_config_and_modules (cmacs_gowl_compositor);

  /* On either failure below, the compositor goes and takes its config
     and module manager with it; startup was never dispatched, so there
     is nothing to shut down.  Clearing it matters to the next
     `gowl-start' as well: a compositor left behind after a module
     failed to load passed for the --gowl early start, and
     `gowl-running-p' said t.  */
  if (!cmacs_gowl_load_default_modules (cmacs_gowl_compositor, &err))
    {
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      g_clear_object (&cmacs_gowl_compositor);
      xsignal1 (Qgowl_error, msg);
    }

  if (!gowl_compositor_start (cmacs_gowl_compositor, &err))
    {
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      g_clear_object (&cmacs_gowl_compositor);
      xsignal1 (Qgowl_error, msg);
    }

  /* Dispatch startup hooks so modules (e.g. wallpaper) can cache the
     compositor reference.  Must happen after gowl_compositor_start(). */
  {
    GowlModuleManager *mgr =
      gowl_compositor_get_module_manager (cmacs_gowl_compositor);
    if (mgr != NULL)
      gowl_module_manager_dispatch_startup (mgr, cmacs_gowl_compositor);
  }

  /* Prefix-key interception: dispatch thread consults the compositor's
     prefix-key-policy (set from Elisp via `cmacs-gowl-focus.el') to
     decide when to redirect keyboard focus to Emacs.  Install the
     intercept unconditionally; it short-circuits when the policy is
     unset (standalone / nested). */
  gowl_compositor_set_key_intercept (cmacs_gowl_compositor,
                                     cmacs_gowl_key_intercept, NULL);

  /* If we came up nested inside another compositor, ask it to stop
     eating Super/Alt-Tab while our surface is focused.  No-op on DRM.
     Must run before the dispatch thread so the parent-display
     roundtrip stays on this thread. */
  cmacs_gowl_inhibit_parent_shortcuts (cmacs_gowl_compositor);

  /* A clipboard watch asked for before this compositor ran, or kept
     from the one `gowl-stop' took away: the kill-ring sync went quiet
     after a restart, with its mode still on.  No thread runs this
     compositor yet, so no lock is needed.  */
  cmacs_gowl_clipboard_rearm ();

  cmacs_gowl_prepare_lock ();
  cmacs_gowl_start_thread ();

  return Qt;
}

/* Closes the IPC socket; defined with the rest of the IPC server, far
   below, but gowl-stop has to reach it before the compositor goes.  */
static void cmacs_gowl_ipc_shutdown (void);

DEFUN ("gowl-stop", Fgowl_stop, Sgowl_stop, 0, 0, 0,
       doc: /* Shut down the gowl compositor.
Every module's shutdown hook runs while the compositor is still alive;
then the compositor is released, and it takes its module manager and
config with it.  A Lisp wrapper of the compositor that has not been
collected yet (see `gowl-compositor') keeps all three alive until it
is.

Signals `error' when called while this thread holds the gowl lock --
from inside a layout function registered with `gowl-register-layout',
say, or a handler the compositor runs synchronously.  Stopping joins
the compositor's thread, which would wait on that lock forever, so the
call is refused instead of freezing the session.  Stop from a timer or
a command instead.

Runs `gowl-stopped-hook' once the compositor is gone.  */)
  (void)
{
  if (cmacs_gowl_compositor != NULL)
    {
      GowlModuleManager *mgr;

      /* The dispatch thread is about to be joined, and it takes this
         lock on every pass.  Held here, that join never returns: the
         whole session freezes.  */
      if (cmacs_gowl_lock_depth > 0)
        error ("gowl-stop called with the gowl lock held "
               "(from a layout function or a compositor callback); "
               "stop the compositor from a timer or a command instead");

      /* The dispatch thread first.  Until it has stopped it may be
         inside the IPC listener -- accepting, answering, or pushing
         an event to a subscriber such as the bar -- and closing the
         listener under it freed the source and objects it was using.
         Once it is joined nothing else runs the event loop.  */
      cmacs_gowl_stop_thread ();

      /* Before the compositor: the listener is an event source on its
         event loop, and the socket file has to be unlinked.  Locked
         anyway, against any other thread that takes the gowl lock.  */
      cmacs_gowl_lock ();
      cmacs_gowl_ipc_shutdown ();
      cmacs_gowl_unlock ();

      gowl_compositor_quit (cmacs_gowl_compositor);

      /* The last point at which a module can let go of the compositor
         cleanly.  gowl's own main() dispatches this before it finalizes
         one; cmacs never did.  */
      mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
      if (mgr != NULL)
        gowl_module_manager_dispatch_shutdown (mgr, cmacs_gowl_compositor);

      cmacs_gowl_forget_compositor_state ();

      /* Takes the module manager and the config with it (see
         cmacs_gowl_hand_over_config_and_modules).  */
      g_clear_object (&cmacs_gowl_compositor);

      /* Lisp that holds work in flight against the compositor (an
         edit-field read whose answer cmacs_gowl_textfield_forget just
         dropped, say) learns here that it will never be answered.
         Every caller of `gowl-stop' passes through this, not only
         `cmacs-gowl-mode'.  No lock is held and the compositor is
         gone, so a hook function cannot wedge it; an error in one is
         reported and does not stop the others.  */
      safe_run_hooks (Qgowl_stopped_hook);
    }
  return Qnil;
}

DEFUN ("gowl-running-p", Fgowl_running_p, Sgowl_running_p, 0, 0, 0,
       doc: /* Return non-nil if the gowl compositor is running. */)
  (void)
{
  return cmacs_gowl_compositor != NULL ? Qt : Qnil;
}

DEFUN ("gowl-grant-focus-to-emacs", Fgowl_grant_focus_to_emacs,
       Sgowl_grant_focus_to_emacs, 0, 0, 0,
       doc: /* Force keyboard focus to the Emacs client right now.
Saves the currently focused gowl client on the seat focus-redirect
stack and moves focus to Emacs's own frame (see `gowl-emacs-client').
Pair with `gowl-return-focus-to-embed' to restore the saved focus.

This is the explicit entry point the prefix-key machinery uses under
the hood; you can also call it from Elisp directly to claim keyboard
focus unconditionally (e.g. from a minibuffer prompt in a program
that the embed has been stealing keys from).

Returns t on success, nil if gowl is not running, if a
keyboard-interactive layer surface currently holds the keyboard, if
the session is locked, or if Emacs has no frame among the compositor's
clients (a nested session).  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *emacs_target;
  GowlSeat   *seat_obj;

  GOWL_CHECK_RUNNING ();

  /* A launcher / on-screen keyboard holding an exclusive grab
     outranks even an explicit grant: taking the keyboard here would
     leave it visible on top of the output and deaf. */
  if (cmacs_gowl_keyboard_is_grabbed ())
    return unbind_to (lock_count, Qnil);

  if (cmacs_gowl_active_focus_token != NULL)
    /* Already redirected — keep the existing token, just idempotent. */
    return unbind_to (lock_count, Qt);

  emacs_target = cmacs_gowl_find_emacs_client (cmacs_gowl_compositor);
  if (emacs_target == NULL)
    return unbind_to (lock_count, Qnil);

  seat_obj = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat_obj == NULL)
    return unbind_to (lock_count, Qnil);

  cmacs_gowl_active_focus_token = gowl_seat_push_focus_redirect (
      seat_obj, emacs_target, GOWL_FOCUS_REASON_EXPLICIT);
  /* Explicit Elisp grants are sticky: the caller wanted to stay
     in Emacs, not run one command and snap back.  Use
     `gowl-return-focus-to-embed' to undo. */
  cmacs_gowl_redirect_is_sticky = TRUE;
  cmacs_gowl_wlr_focus_client (cmacs_gowl_compositor, emacs_target);
  wl_display_flush_clients (
    gowl_compositor_get_wl_display (cmacs_gowl_compositor));

  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-return-focus-to-embed", Fgowl_return_focus_to_embed,
       Sgowl_return_focus_to_embed, 0, 0, 0,
       doc: /* Restore the embed focus saved by `gowl-grant-focus-to-emacs'.
Pops the active #GowlFocusToken and re-sends a wlr_seat keyboard
enter for the recorded client.  No-op if no redirect is active.

Also a no-op while a keyboard-interactive layer surface (a launcher
such as wofi, an on-screen keyboard) or the session lock holds the
keyboard: the redirect
token is deliberately left on the stack so that this runs again from
`post-command-hook' once the launcher goes away.  Popping the token
here would hand the keyboard back to the embed and leave the launcher
visible but deaf.

Returns t if a token was popped, nil otherwise.  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlSeat   *seat_obj;
  gpointer    saved;
  GowlClient *target;

  if (cmacs_gowl_compositor == NULL
      || cmacs_gowl_active_focus_token == NULL)
    return unbind_to (lock_count, Qnil);

  /* Keep the token: `post-command-hook' calls this after every
     command, so the pop happens on the first command after the
     launcher unmaps.  The grab is derived from live surface state,
     so it cannot wedge the redirect permanently. */
  if (cmacs_gowl_keyboard_is_grabbed ())
    return unbind_to (lock_count, Qnil);

  seat_obj = gowl_compositor_get_seat (cmacs_gowl_compositor);
  /* The token holds the client weakly: NULL here once its window is
     destroyed, so an embed that exited while Emacs held the keyboard
     restores nobody.  A reference of our own across the pop, which
     calls into the seat.  */
  saved = gowl_focus_token_dup_saved_client (
      cmacs_gowl_active_focus_token);
  target = (GowlClient *) saved;

  /* Pop first so the GowlSeat tracker is consistent even if the
     downstream wlr focus move below fails. */
  gowl_seat_pop_focus_redirect (seat_obj, cmacs_gowl_active_focus_token);
  cmacs_gowl_active_focus_token = NULL;
  cmacs_gowl_redirect_is_sticky = FALSE;

  if (target != NULL)
    {
      if (!gowl_client_is_destroyed (target))
        cmacs_gowl_wlr_focus_client (cmacs_gowl_compositor, target);
      g_object_unref (target);
    }
  wl_display_flush_clients (
    gowl_compositor_get_wl_display (cmacs_gowl_compositor));

  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-focus-redirect-active-p", Fgowl_focus_redirect_active_p,
       Sgowl_focus_redirect_active_p, 0, 0, 0,
       doc: /* Return non-nil if a prefix-key focus redirect is active.
Useful for post-command-hook gating — Elisp only has to call
`gowl-return-focus-to-embed' when this returns t.  */)
  (void)
{
  return cmacs_gowl_active_focus_token != NULL ? Qt : Qnil;
}

DEFUN ("gowl-focus-redirect-sticky-p", Fgowl_focus_redirect_sticky_p,
       Sgowl_focus_redirect_sticky_p, 0, 0, 0,
       doc: /* Return non-nil if the active focus redirect is "sticky".
Sticky redirects (plain ESC) stay put until the user explicitly
returns focus to the embed — they do NOT auto-pop after the next
command.  Regular prefix-key redirects (C-x etc) do auto-pop and
return nil here.  Returns nil when no redirect is active.  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  return unbind_to (lock_count, (cmacs_gowl_active_focus_token != NULL
          && cmacs_gowl_redirect_is_sticky) ? Qt : Qnil);
}

/* -----------------------------------------------------------------
 * Workspace DEFUNs.  Delegate to the compositor's installed
 * GowlWorkspaceProvider.  When no provider is installed every
 * function returns nil / 0 — standalone gowl + nested behaviour.
 * ----------------------------------------------------------------- */

static GowlWorkspaceProvider *
cmacs_gowl_provider_or_null (void)
{
  if (cmacs_gowl_compositor == NULL)
    return NULL;
  return gowl_compositor_get_workspace_provider (cmacs_gowl_compositor);
}

DEFUN ("gowl-workspace-provider-installed-p",
       Fgowl_workspace_provider_installed_p,
       Sgowl_workspace_provider_installed_p, 0, 0, 0,
       doc: /* Return non-nil if a workspace provider is attached.
cmacs `--gowl' installs a `GowlFrameWorkspaceManager' at mode
enable; standalone gowl leaves the compositor without a provider.  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();

  return unbind_to (lock_count,
                    cmacs_gowl_provider_or_null () != NULL ? Qt : Qnil);
}

DEFUN ("gowl-install-frame-workspace-manager",
       Fgowl_install_frame_workspace_manager,
       Sgowl_install_frame_workspace_manager, 0, 0, 0,
       doc: /* Install the default GowlFrameWorkspaceManager.
A one-workspace-per-frame provider is attached to the compositor,
which takes over emitting the `workspace-*` signals.  Call once at
mode enable; subsequent calls are no-ops (the existing provider is
retained).

Returns t on success, nil if gowl is not running.  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlWorkspaceProvider *existing;
  GowlFrameWorkspaceManager *mgr;

  GOWL_CHECK_RUNNING ();
  existing = gowl_compositor_get_workspace_provider (cmacs_gowl_compositor);
  if (existing != NULL)
    return unbind_to (lock_count, Qt);

  mgr = gowl_frame_workspace_manager_new ();
  gowl_compositor_set_workspace_provider (
      cmacs_gowl_compositor,
      GOWL_WORKSPACE_PROVIDER (mgr));
  g_object_unref (mgr);  /* compositor holds its own ref */

  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-uninstall-workspace-provider",
       Fgowl_uninstall_workspace_provider,
       Sgowl_uninstall_workspace_provider, 0, 0, 0,
       doc: /* Detach any installed workspace provider.
Subsequent workspace DEFUNs will return nil.  Useful when
disabling cmacs-gowl-mode while keeping gowl running.

Returns t on success.  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();

  GOWL_CHECK_RUNNING ();
  gowl_compositor_set_workspace_provider (cmacs_gowl_compositor, NULL);
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-workspace-create", Fgowl_workspace_create,
       Sgowl_workspace_create, 0, 2, 0,
       doc: /* Allocate a new workspace and return its numeric id.
Optional NAME is a display string (nil for none).  Optional TAG-MASK
is an integer tag bitmask (default 1, meaning "tag 1 visible").
Emits the compositor's `workspace-created' signal on success.

Returns the new workspace id (integer), or nil when no workspace
provider is installed.  */)
  (Lisp_Object name, Lisp_Object tag_mask)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlWorkspaceProvider *provider;
  GowlWorkspace         *ws;
  const gchar           *name_c = NULL;
  guint32                mask   = 1;
  guint64                id_val;

  GOWL_CHECK_RUNNING ();
  /* The provider is asked for under the lock: it can be replaced by
     `gowl-uninstall-workspace-provider' or a module.  */
  provider = cmacs_gowl_provider_or_null ();
  if (provider == NULL)
    return unbind_to (lock_count, Qnil);

  if (STRINGP (name))
    name_c = SSDATA (name);
  if (FIXNUMP (tag_mask))
    mask = (guint32) XFIXNUM (tag_mask);

  ws = gowl_workspace_provider_create (provider, name_c, mask);
  if (ws == NULL)
    return unbind_to (lock_count, Qnil);
  gowl_compositor_emit_workspace_created (cmacs_gowl_compositor, ws);
  id_val = gowl_workspace_get_id (ws);

  return unbind_to (lock_count, make_uint (id_val));
}

DEFUN ("gowl-workspace-switch", Fgowl_workspace_switch,
       Sgowl_workspace_switch, 1, 1, 0,
       doc: /* Make workspace ID the active workspace.
Emits `workspace-switched' with the previous and new workspace.
Returns t on success, nil if no provider is installed, the id is
unknown, or the workspace was already active.  */)
  (Lisp_Object id)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlWorkspaceProvider *provider;
  GowlWorkspace         *from;
  GowlWorkspace         *to;

  CHECK_FIXNUM (id);
  GOWL_CHECK_RUNNING ();
  provider = cmacs_gowl_provider_or_null ();
  if (provider == NULL)
    return unbind_to (lock_count, Qnil);

  to = gowl_workspace_provider_lookup (provider, XFIXNUM (id));
  if (to == NULL)
    return unbind_to (lock_count, Qnil);

  from = gowl_workspace_provider_get_current (provider);
  if (!gowl_workspace_provider_switch_to (provider, to))
    return unbind_to (lock_count, Qnil);

  gowl_compositor_emit_workspace_switched (cmacs_gowl_compositor,
                                            from, to);
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-workspace-destroy", Fgowl_workspace_destroy,
       Sgowl_workspace_destroy, 1, 1, 0,
       doc: /* Remove workspace ID.
Emits `workspace-destroyed'.  Returns t on success, nil on
unknown id or when no provider is installed.  */)
  (Lisp_Object id)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlWorkspaceProvider *provider;
  GowlWorkspace         *ws;

  CHECK_FIXNUM (id);
  GOWL_CHECK_RUNNING ();
  provider = cmacs_gowl_provider_or_null ();
  if (provider == NULL)
    return unbind_to (lock_count, Qnil);

  ws = gowl_workspace_provider_lookup (provider, XFIXNUM (id));
  if (ws == NULL)
    return unbind_to (lock_count, Qnil);

  /* Hold a reference across the emit — the provider is about to
     drop its last ref when destroy() returns, and we want
     listeners to see a valid GObject during dispatch. */
  g_object_ref (ws);
  gowl_compositor_emit_workspace_destroyed (cmacs_gowl_compositor, ws);
  gowl_workspace_provider_destroy (provider, ws);
  g_object_unref (ws);

  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-workspace-current", Fgowl_workspace_current,
       Sgowl_workspace_current, 0, 0, 0,
       doc: /* Return the active workspace id, or nil if none.  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlWorkspaceProvider *provider;
  GowlWorkspace         *ws;

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);

  provider = cmacs_gowl_provider_or_null ();
  if (provider == NULL)
    return unbind_to (lock_count, Qnil);

  ws = gowl_workspace_provider_get_current (provider);
  if (ws == NULL)
    return unbind_to (lock_count, Qnil);

  return unbind_to (lock_count, make_uint (gowl_workspace_get_id (ws)));
}

DEFUN ("gowl-workspace-list", Fgowl_workspace_list,
       Sgowl_workspace_list, 0, 0, 0,
       doc: /* Return a list of workspace plists.
Each entry is (:id ID :name NAME :tag-mask MASK).  Empty when no
provider is installed.  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlWorkspaceProvider *provider;
  GList                 *all, *it;
  Lisp_Object            result = Qnil;

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);

  provider = cmacs_gowl_provider_or_null ();
  if (provider == NULL)
    return unbind_to (lock_count, Qnil);

  all = gowl_workspace_provider_list (provider);
  for (it = all; it != NULL; it = it->next)
    {
      GowlWorkspace *ws   = (GowlWorkspace *) it->data;
      const gchar   *name = gowl_workspace_get_name (ws);

      /* Build (:id ID :name NAME :tag-mask MASK) as a plist.
         Plain string keys so we don't depend on any specific
         QC-symbol already existing in this translation unit. */
      Lisp_Object plist = Qnil;
      plist = Fcons (make_uint (gowl_workspace_get_tag_mask (ws)), plist);
      plist = Fcons (intern_c_string (":tag-mask"), plist);
      plist = Fcons (name != NULL ? build_string (name) : Qnil, plist);
      plist = Fcons (intern_c_string (":name"), plist);
      plist = Fcons (make_uint (gowl_workspace_get_id (ws)), plist);
      plist = Fcons (intern_c_string (":id"), plist);

      result = Fcons (plist, result);
    }
  g_list_free (all);

  return unbind_to (lock_count, Fnreverse (result));
}


/* Singleton default session provider, lazily created on first use. */
static GowlSessionProvider *cmacs_gowl_session_provider = NULL;

static GowlSessionProvider *
cmacs_gowl_get_session_provider (void)
{
  if (cmacs_gowl_session_provider == NULL)
    cmacs_gowl_session_provider =
      GOWL_SESSION_PROVIDER (gowl_session_default_new ());
  return cmacs_gowl_session_provider;
}

DEFUN ("gowl-session-save", Fgowl_session_save, Sgowl_session_save,
       1, 1, 0,
       doc: /* Write the compositor session state to PATH as YAML.
PATH is a filesystem path; it is overwritten if it exists.  The
snapshot includes per-monitor mfact/nmaster and a per-client
summary (app-id, title, tags, floating, geometry).  Signals nil on
error (with message) or the path on success.  */)
  (Lisp_Object path)
{
  g_autoptr (GFile) file = NULL;
  g_autoptr (GError) err = NULL;

  CHECK_STRING (path);
  GOWL_CHECK_RUNNING ();

  file = g_file_new_for_path (SSDATA (path));
  cmacs_gowl_lock ();
  if (!gowl_session_provider_save (cmacs_gowl_get_session_provider (),
                                   cmacs_gowl_compositor, file, &err))
    {
      cmacs_gowl_unlock ();
      message ("gowl-session-save failed: %s",
               err != NULL ? err->message : "(unknown)");
      return Qnil;
    }
  cmacs_gowl_unlock ();
  return path;
}

DEFUN ("gowl-session-restore", Fgowl_session_restore, Sgowl_session_restore,
       1, 1, 0,
       doc: /* Load session state from PATH and apply it.
Per-monitor layout parameters are applied immediately; per-client
entries are queued as rules against the running GowlConfig so that
subsequently-mapped clients matching by app-id inherit the saved
tags/floating/geometry.

Returns t on success, nil on error.  */)
  (Lisp_Object path)
{
  g_autoptr (GFile) file = NULL;
  g_autoptr (GError) err = NULL;

  CHECK_STRING (path);
  GOWL_CHECK_RUNNING ();

  file = g_file_new_for_path (SSDATA (path));
  cmacs_gowl_lock ();
  if (!gowl_session_provider_load (cmacs_gowl_get_session_provider (),
                                   cmacs_gowl_compositor, file, &err))
    {
      cmacs_gowl_unlock ();
      message ("gowl-session-restore failed: %s",
               err != NULL ? err->message : "(unknown)");
      return Qnil;
    }
  cmacs_gowl_unlock ();
  return Qt;
}

DEFUN ("gowl-set-prefix-key-policy",
       Fgowl_set_prefix_key_policy, Sgowl_set_prefix_key_policy,
       1, 1, 0,
       doc: /* Install a list of keybind STRINGS as the prefix-key policy.
Each element is a keybind string parseable by `gowl-keybind-parse'
(e.g. "Control+x", "Control+c", "Meta+x", "Control+g").  When a
press matches one of these WHILE an embedded client has keyboard
focus, the compositor redirects focus to Emacs so the key chain
reaches the minibuffer/keymap as expected.

Passing nil clears any installed policy and restores standalone
compositor behaviour (embeds own keyboard focus uninterrupted).

Returns t on success.  */)
  (Lisp_Object keys)
{
  GowlStaticPrefixKeyPolicy *policy;

  GOWL_CHECK_RUNNING ();

  if (NILP (keys))
    {
      cmacs_gowl_lock ();
      gowl_compositor_set_prefix_key_policy (cmacs_gowl_compositor, NULL);
      cmacs_gowl_unlock ();
      return Qt;
    }

  CHECK_LIST (keys);

  policy = gowl_static_prefix_key_policy_new ();
  {
    Lisp_Object tail = keys;
    while (CONSP (tail))
      {
        Lisp_Object entry = XCAR (tail);
        if (STRINGP (entry))
          gowl_static_prefix_key_policy_add_from_string (
              policy, SSDATA (entry));
        tail = XCDR (tail);
      }
  }

  cmacs_gowl_lock ();
  gowl_compositor_set_prefix_key_policy (
      cmacs_gowl_compositor,
      GOWL_PREFIX_KEY_POLICY (policy));
  cmacs_gowl_unlock ();
  /* set_prefix_key_policy takes its own ref; drop ours. */
  g_object_unref (policy);

  return Qt;
}

DEFUN ("gowl-socket-name", Fgowl_socket_name, Sgowl_socket_name, 0, 0, 0,
       doc: /* Return the Wayland socket name of the gowl compositor.
This is the value of WAYLAND_DISPLAY that clients should use to
connect (e.g. "wayland-1").  Returns nil if the compositor is not
running or the socket name is unavailable. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  const gchar *name;

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);

  name = gowl_compositor_get_socket_name (cmacs_gowl_compositor);
  if (name == NULL)
    return unbind_to (lock_count, Qnil);

  return unbind_to (lock_count, build_string (name));
}


/* ══════════════════════════════════════════════════════════════════════
 * GOBJECT ACCESSORS — full runtime GI control
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-compositor", Fgowl_compositor, Sgowl_compositor, 0, 0, 0,
       doc: /* Return the GowlCompositor GObject.
This allows full GI control: gobject-get, gobject-set, gobject-connect,
gobject-list-properties, gobject-list-signals all work on this object.
From bacon: cmacsgi gi-method compositor "get_clients" */)
  (void)
{
  GOWL_CHECK_RUNNING ();
  return cmacs_gobject_wrap (G_OBJECT (cmacs_gowl_compositor));
}

DEFUN ("gowl-config-object", Fgowl_config_object, Sgowl_config_object,
       0, 0, 0,
       doc: /* Return the GowlConfig GObject for runtime config changes.
Use gobject-set to modify properties at runtime:
  (gobject-set (gowl-config-object) "border-width" 3) */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  /* Wrapped under the lock: the wrapper takes a reference of its own,
     so the config cannot be replaced and released between the read
     and the ref.  */
  return unbind_to (count, cmacs_gobject_wrap (G_OBJECT (config)));
}

DEFUN ("gowl-module-manager", Fgowl_module_manager, Sgowl_module_manager,
       0, 0, 0,
       doc: /* Return the GowlModuleManager GObject. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;

  GOWL_CHECK_RUNNING ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (mgr)));
}


/* ══════════════════════════════════════════════════════════════════════
 * CLIENT MANAGEMENT
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-list-clients", Fgowl_list_clients, Sgowl_list_clients,
       0, 0, 0,
       doc: /* Return a list of managed window client objects. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GList *clients, *l;
  Lisp_Object result = Qnil;

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);

  clients = gowl_compositor_get_clients (cmacs_gowl_compositor);
  for (l = clients; l != NULL; l = l->next)
    result = Fcons (cmacs_gobject_wrap (G_OBJECT (l->data)), result);

  return unbind_to (lock_count, Fnreverse (result));
}

DEFUN ("gowl-client-count", Fgowl_client_count, Sgowl_client_count,
       0, 0, 0,
       doc: /* Return the number of managed clients. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, make_fixnum (0));
  return unbind_to (lock_count, make_fixnum (
    (EMACS_INT)gowl_compositor_get_client_count (cmacs_gowl_compositor)));
}

DEFUN ("gowl-focused-client", Fgowl_focused_client, Sgowl_focused_client,
       0, 0, 0,
       doc: /* Return the currently focused client, or nil. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);

  c = gowl_compositor_get_focused_client (cmacs_gowl_compositor);
  if (c == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (c)));
}

DEFUN ("gowl-focus-client", Fgowl_focus_client, Sgowl_focus_client,
       1, 1, 0,
       doc: /* Focus CLIENT, revealing its tag (workspace) on its monitor.
Switches CLIENT's monitor to show CLIENT's tags, gives it keyboard
focus, and re-tiles — so this works even when CLIENT lives on a tag
or monitor that is not currently viewed.  Embedded clients (which
live inside Emacs windows) only have their tag revealed; keyboard
focus stays with Emacs. */)
  (Lisp_Object client)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);

  gowl_compositor_show_client (cmacs_gowl_compositor, c);
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-close-client", Fgowl_close_client, Sgowl_close_client,
       1, 1, 0,
       doc: /* Close CLIENT window. */)
  (Lisp_Object client)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *resolved;

  /* A wrapper kept across `gowl-stop' names a client of a compositor
     that is gone; closing it would reach freed wlroots state.  */
  GOWL_CHECK_RUNNING ();
  resolved = gowl_resolve_client (client);
  gowl_client_close (resolved);
  /* The close request is a protocol event: cmacs_gowl_unlock wakes
     the dispatch thread so it goes out now.  */
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-client-info", Fgowl_client_info, Sgowl_client_info,
       1, 1, 0,
       doc: /* Return an alist of info about CLIENT.
Keys: id, title, app-id, tags, floating, embedded, geometry, destroyed.
ID is the client's unique number, the one gowl commands such as
"scratchpad-add ID" take.  TAGS is 0 for a window on no tag: a hidden
overlay, such as a window in the rolled-away scratchpad.

Unlike the DEFUNs that act on a client, this answers for a wrapper
whose window is gone too, so a `client-removed' hook can still tell
which window it was: DESTROYED is then t and the rest read as for an
unmapped window. */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  gint x, y, w, h;

  c = gowl_resolve_client_for_query (client);
  gowl_client_get_geometry (c, &x, &y, &w, &h);

  return unbind_to (count, CALLN (Flist,
    Fcons (intern_c_string ("id"),
           make_fixnum ((EMACS_INT) gowl_client_get_id (c))),
    Fcons (intern_c_string ("title"),
           build_string (gowl_client_get_title (c) ? : "")),
    Fcons (intern_c_string ("app-id"),
           build_string (gowl_client_get_app_id (c) ? : "")),
    Fcons (intern_c_string ("tags"),
           make_fixnum ((EMACS_INT)gowl_client_get_tags (c))),
    Fcons (intern_c_string ("floating"),
           gowl_client_get_floating (c) ? Qt : Qnil),
    Fcons (intern_c_string ("fullscreen"),
           gowl_client_get_fullscreen (c) ? Qt : Qnil),
    Fcons (intern_c_string ("embedded"),
           gowl_client_get_embedded (c) ? Qt : Qnil),
    Fcons (intern_c_string ("geometry"),
           list4 (make_fixnum (x), make_fixnum (y),
                  make_fixnum (w), make_fixnum (h))),
    Fcons (intern_c_string ("destroyed"),
           gowl_client_is_destroyed (c) ? Qt : Qnil)));
}

DEFUN ("gowl-client-destroyed-p", Fgowl_client_destroyed_p,
       Sgowl_client_destroyed_p, 1, 1, 0,
       doc: /* Return t if CLIENT's window is gone.
A Lisp wrapper keeps its client object alive after the window is
destroyed; every DEFUN that acts on a client refuses such a wrapper
with `gowl-error' "window is gone".  Ask this first to avoid the
error.  */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c = gowl_resolve_client_for_query (client);

  return unbind_to (count, gowl_client_is_destroyed (c) ? Qt : Qnil);
}

DEFUN ("gowl-move-client", Fgowl_move_client, Sgowl_move_client,
       3, 3, 0,
       doc: /* Move CLIENT to position X, Y in compositor coordinates.
Updates the scene graph and sends a configure to the client. */)
  (Lisp_Object client, Lisp_Object x, Lisp_Object y)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  gint cx, cy, cw, ch;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (x);
  CHECK_FIXNUM (y);

  /* The geometry is read under the lock too: it is the dispatch
     thread's, and the size kept here must be the size it has now.  */
  c = gowl_resolve_client (client);
  gowl_client_get_geometry (c, &cx, &cy, &cw, &ch);
  gowl_compositor_resize_client (cmacs_gowl_compositor, c,
                                 (gint) XFIXNUM (x), (gint) XFIXNUM (y),
                                 cw, ch);
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-resize-client", Fgowl_resize_client, Sgowl_resize_client,
       3, 3, 0,
       doc: /* Resize CLIENT to W x H pixels.
Updates the scene graph and sends a configure to the client. */)
  (Lisp_Object client, Lisp_Object w, Lisp_Object h)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  gint cx, cy, cw, ch;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (w);
  CHECK_FIXNUM (h);

  /* Position read under the lock, as in `gowl-move-client'.  */
  c = gowl_resolve_client (client);
  gowl_client_get_geometry (c, &cx, &cy, &cw, &ch);
  gowl_compositor_resize_client (cmacs_gowl_compositor, c,
                                 cx, cy,
                                 (gint) XFIXNUM (w), (gint) XFIXNUM (h));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-client-set-geometry", Fgowl_client_set_geometry,
       Sgowl_client_set_geometry, 5, 5, 0,
       doc: /* Set CLIENT's geometry to X Y W H in one call.
Wraps `gowl-move-client' + `gowl-resize-client' into a single
compositor `resize-client' call so the scene graph and the client's
xdg-configure see a consistent rectangle on the same tick.  Used
by the buffer-mode reconciler to push `window-body-pixel-edges'
to the compositor on every Emacs window change.  */)
  (Lisp_Object client, Lisp_Object x, Lisp_Object y,
   Lisp_Object w, Lisp_Object h)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (x);
  CHECK_FIXNUM (y);
  CHECK_FIXNUM (w);
  CHECK_FIXNUM (h);

  c = gowl_resolve_client (client);
  gowl_compositor_resize_client (cmacs_gowl_compositor, c,
                                 (gint) XFIXNUM (x), (gint) XFIXNUM (y),
                                 (gint) XFIXNUM (w), (gint) XFIXNUM (h));
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-client-add-mirror", Fgowl_client_add_mirror,
       Sgowl_client_add_mirror, 5, 5, 0,
       doc: /* Add a mirror scene node duplicating CLIENT at X Y W H.
The mirror displays CLIENT's root surface buffer at the given
compositor coordinates and updates on every client commit.
Returns the new mirror's view id (integer), which the caller uses
for subsequent update/remove calls.

Used under cmacs `--gowl` to render the same embedded client in
multiple Emacs windows (e.g. after C-x 3 over a gowl app buffer).
Returns nil on failure.  */)
  (Lisp_Object client, Lisp_Object x, Lisp_Object y,
   Lisp_Object w, Lisp_Object h)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  GowlMirror *m;
  guint64 view_id;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (x);
  CHECK_FIXNUM (y);
  CHECK_FIXNUM (w);
  CHECK_FIXNUM (h);

  c = gowl_resolve_client (client);
  m = gowl_client_add_mirror (c,
                               (gint) XFIXNUM (x), (gint) XFIXNUM (y),
                               (gint) XFIXNUM (w), (gint) XFIXNUM (h));
  if (m == NULL)
    return unbind_to (lock_count, Qnil);

  /* Read before the lock goes: the mirror is owned by the client's
     list (transfer none), and a window destroyed on the dispatch
     thread the moment the lock is released frees it with that list.  */
  view_id = gowl_mirror_get_view_id (m);
  return unbind_to (lock_count, make_uint (view_id));
}

DEFUN ("gowl-client-update-mirror", Fgowl_client_update_mirror,
       Sgowl_client_update_mirror, 6, 6, 0,
       doc: /* Reposition mirror VIEW-ID belonging to CLIENT.
Moves and resizes the mirror's scene node in one call.  Returns
t on success, nil if VIEW-ID does not match any mirror of CLIENT.  */)
  (Lisp_Object client, Lisp_Object view_id,
   Lisp_Object x, Lisp_Object y,
   Lisp_Object w, Lisp_Object h)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  GowlMirror *match;
  GList      *all, *it;
  guint64     target;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (view_id);
  CHECK_FIXNUM (x);
  CHECK_FIXNUM (y);
  CHECK_FIXNUM (w);
  CHECK_FIXNUM (h);

  c = gowl_resolve_client (client);
  target = (guint64) XFIXNUM (view_id);

  match = NULL;
  all = gowl_client_list_mirrors (c);
  for (it = all; it != NULL; it = it->next)
    {
      GowlMirror *m = GOWL_MIRROR (it->data);
      if (gowl_mirror_get_view_id (m) == target)
        {
          match = m;
          break;
        }
    }
  g_list_free (all);

  if (match == NULL)
    {
      return unbind_to (lock_count, Qnil);
    }

  gowl_client_update_mirror (c, match,
                              (gint) XFIXNUM (x), (gint) XFIXNUM (y),
                              (gint) XFIXNUM (w), (gint) XFIXNUM (h));
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-client-remove-mirror", Fgowl_client_remove_mirror,
       Sgowl_client_remove_mirror, 2, 2, 0,
       doc: /* Remove mirror VIEW-ID from CLIENT.
Destroys the mirror's scene node and drops the commit listener.
Returns t on success, nil if VIEW-ID does not match.  */)
  (Lisp_Object client, Lisp_Object view_id)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  GowlMirror *match;
  GList      *all, *it;
  guint64     target;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (view_id);

  c = gowl_resolve_client (client);
  target = (guint64) XFIXNUM (view_id);

  match = NULL;
  all = gowl_client_list_mirrors (c);
  for (it = all; it != NULL; it = it->next)
    {
      GowlMirror *m = GOWL_MIRROR (it->data);
      if (gowl_mirror_get_view_id (m) == target)
        {
          match = m;
          break;
        }
    }
  g_list_free (all);

  if (match == NULL)
    {
      return unbind_to (lock_count, Qnil);
    }

  gowl_client_remove_mirror (c, match);
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-client-list-mirrors", Fgowl_client_list_mirrors,
       Sgowl_client_list_mirrors, 1, 1, 0,
       doc: /* Return a list of mirror plists for CLIENT.
Each entry is (:view-id ID :x X :y Y :w W :h H).  Empty list if
CLIENT has no mirrors.  */)
  (Lisp_Object client)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient  *c;
  GList       *all, *it;
  Lisp_Object  result = Qnil;

  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);

  all = gowl_client_list_mirrors (c);
  for (it = all; it != NULL; it = it->next)
    {
      GowlMirror *m = GOWL_MIRROR (it->data);
      gint        mx, my, mw, mh;
      Lisp_Object plist = Qnil;

      gowl_mirror_get_geometry (m, &mx, &my, &mw, &mh);
      plist = Fcons (make_fixnum (mh), plist);
      plist = Fcons (intern_c_string (":h"), plist);
      plist = Fcons (make_fixnum (mw), plist);
      plist = Fcons (intern_c_string (":w"), plist);
      plist = Fcons (make_fixnum (my), plist);
      plist = Fcons (intern_c_string (":y"), plist);
      plist = Fcons (make_fixnum (mx), plist);
      plist = Fcons (intern_c_string (":x"), plist);
      plist = Fcons (make_uint (gowl_mirror_get_view_id (m)), plist);
      plist = Fcons (intern_c_string (":view-id"), plist);

      result = Fcons (plist, result);
    }
  g_list_free (all);
  return unbind_to (lock_count, Fnreverse (result));
}

/* Re-tile the monitor C is on.  The raw setters of a client or a monitor
   only store; a window moved to a hidden tag stayed on screen until
   something else arranged.  Under the gowl lock.  */
static void
gowl_arrange_client_monitor (GowlClient *c)
{
  gpointer mon = gowl_client_get_monitor (c);

  if (cmacs_gowl_compositor != NULL && mon != NULL)
    gowl_compositor_arrange (cmacs_gowl_compositor, GOWL_MONITOR (mon));
}

DEFUN ("gowl-set-tags", Fgowl_set_tags, Sgowl_set_tags, 2, 2, 0,
       doc: /* Set TAGS bitmask on CLIENT and re-tile its monitor. */)
  (Lisp_Object client, Lisp_Object tags)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  CHECK_FIXNAT (tags);
  c = gowl_resolve_client (client);
  gowl_client_set_tags (c, (guint32)XFIXNAT (tags));
  gowl_arrange_client_monitor (c);
  return unbind_to (count, Qnil);
}

DEFUN ("gowl-toggle-client-floating", Fgowl_toggle_client_floating,
       Sgowl_toggle_client_floating, 1, 1, 0,
       doc: /* Toggle floating state of CLIENT.
Reparents CLIENT's scene node to the FLOAT or TILE layer and
re-arranges the layout so neighbouring tiled clients reclaim
or yield space.  Signals an error if CLIENT is embedded — use
`cmacs-gowl-embed-release' to free an embedded client first. */)
  (Lisp_Object client)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  /* A wrapper kept across `gowl-stop' names a client of a compositor
     that is gone.  */
  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);
  /* Signals under the scoped lock, which the specpdl releases.  */
  if (gowl_client_get_embedded (c))
    error ("gowl: client is embedded; release it first");
  gowl_compositor_set_floating (cmacs_gowl_compositor, c,
                                 !gowl_client_get_floating (c));
  return unbind_to (lock_count, gowl_client_get_floating (c) ? Qt : Qnil);
}

DEFUN ("gowl-set-client-floating", Fgowl_set_client_floating,
       Sgowl_set_client_floating, 2, 2, 0,
       doc: /* Set floating state of CLIENT to FLOATING.
Reparents the scene node to the FLOAT or TILE layer and
re-arranges the layout.  Unlike `gowl-toggle-client-floating'
this accepts embedded clients — callers releasing a previously
embedded client should clear `gowl-set-client-embedded' first
and then use this to move the client into the float layer. */)
  (Lisp_Object client, Lisp_Object floating)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c = gowl_resolve_client (client);
  gowl_compositor_set_floating (cmacs_gowl_compositor, c, !NILP (floating));
  return unbind_to (lock_count, NILP (floating) ? Qnil : Qt);
}

DEFUN ("gowl-toggle-client-fullscreen", Fgowl_toggle_client_fullscreen,
       Sgowl_toggle_client_fullscreen, 1, 1, 0,
       doc: /* Toggle fullscreen state of CLIENT.
Returns t when CLIENT is now fullscreen.

Taking a window out of fullscreen also refuses its own later requests
to go back in, until something puts it back: a game re-asserts
fullscreen the instant it loses it -- some engines on every frame --
and without that the window could not be recovered.  Putting it back in
lifts the refusal, so this stays a plain toggle from the caller's
side.  Same behaviour as the `toggle_fullscreen' keybind, which is
Super+f by default.  */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c = gowl_resolve_client (client);
  gowl_client_set_fullscreen (c, !gowl_client_get_fullscreen (c));
  return unbind_to (count, gowl_client_get_fullscreen (c) ? Qt : Qnil);
}

DEFUN ("gowl-set-client-urgent", Fgowl_set_client_urgent,
       Sgowl_set_client_urgent, 2, 2, 0,
       doc: /* Set URGENT flag on CLIENT. */)
  (Lisp_Object client, Lisp_Object urgent)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  gowl_client_set_urgent (gowl_resolve_client (client), !NILP (urgent));
  return unbind_to (count, Qnil);
}

DEFUN ("gowl-move-client-to-monitor", Fgowl_move_client_to_monitor,
       Sgowl_move_client_to_monitor, 2, 2, 0,
       doc: /* Move CLIENT to MONITOR and re-tile both outputs.
CLIENT takes the tags MONITOR is showing, so it is visible there (as
the `move_to_monitor' keybind does).  Signals an error when CLIENT is not mapped (a
window hidden to the tray, say) or when MONITOR is switched off or out
of the output layout, such as a lid-closed laptop panel.  Also when
CLIENT is embedded in an Emacs window or staged: its place is not the
tiling's (`cmacs-gowl-embed-release' frees an embed first; a staged
window is presented, never moved onto a screen).  */)
  (Lisp_Object client, Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c = gowl_resolve_client (client);
  GowlMonitor *mon = gowl_resolve_monitor (monitor);

  /* The raw gowl_client_set_monitor setter used to be called here: no
     re-tile on either output, no resize into the new area, no
     output-enter.  And on an unmapped window -- in no client list, so
     nothing re-homes it when an output goes -- it left a pointer to
     a monitor that an unplug then freed, read again when the window
     mapped.  */
  if (g_list_find (gowl_compositor_get_clients (cmacs_gowl_compositor),
                   c) == NULL)
    error ("gowl: client is not mapped");
  /* setmon gives the window the new output's viewed tags and re-tiles
     it: an embed would be pulled out of its Emacs window into the
     tiling, and a staged window (isembedded too, on no output of the
     layout) would land on the person's screen without being presented.
     The IPC socket refuses to move isembedded windows for the same
     reason.  Staged is checked on its own as well, so this holds even
     if staging stops implying the embedded flag.  */
  if (gowl_compositor_client_is_staged (cmacs_gowl_compositor, c))
    error ("gowl: client is staged; present it instead");
  if (gowl_client_get_embedded (c))
    error ("gowl: client is embedded; release it first");
  if (mon != NULL && !gowl_monitor_is_usable (mon))
    error ("gowl: monitor %s is off or out of the layout",
           gowl_monitor_get_name (mon) != NULL
           ? gowl_monitor_get_name (mon) : "?");
  if (mon != NULL)
    gowl_compositor_move_client (cmacs_gowl_compositor, c, mon, 0);
  return unbind_to (count, Qnil);
}

DEFUN ("gowl-client-pid", Fgowl_client_pid, Sgowl_client_pid, 1, 1, 0,
       doc: /* Return the PID of CLIENT's process. */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  /* A question, so a destroyed client answers (-1) instead of
     signalling; see gowl_resolve_client_for_query.  */
  return unbind_to (count, make_fixnum ((EMACS_INT)gowl_client_get_pid (
    gowl_resolve_client_for_query (client))));
}

DEFUN ("gowl-find-client", Fgowl_find_client, Sgowl_find_client,
       1, 2, 0,
       doc: /* Find a client matching PATTERN.
Optional second arg BY is a symbol: `app-id' (default), `title',
or `pid' (PATTERN is a PID integer). */)
  (Lisp_Object pattern, Lisp_Object by)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c = NULL;

  GOWL_CHECK_RUNNING ();

  if (!NILP (by) && EQ (by, intern_c_string ("pid")))
    {
      /* Search by PID: iterate all clients. */
      pid_t target;
      GList *clients, *l;

      CHECK_FIXNUM (pattern);
      target = (pid_t) XFIXNUM (pattern);
      clients = gowl_compositor_get_clients (cmacs_gowl_compositor);
      for (l = clients; l != NULL; l = l->next)
        {
          GowlClient *candidate = GOWL_CLIENT (l->data);
          if (gowl_client_get_pid (candidate) == target)
            {
              c = candidate;
              break;
            }
        }
    }
  else
    {
      CHECK_STRING (pattern);
      if (!NILP (by) && EQ (by, intern_c_string ("title")))
        c = gowl_compositor_find_client_by_title (cmacs_gowl_compositor,
                                                   SSDATA (pattern));
      else
        c = gowl_compositor_find_client_by_app_id (cmacs_gowl_compositor,
                                                    SSDATA (pattern));
    }

  if (c == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (c)));
}


/* ══════════════════════════════════════════════════════════════════════
 * PROCESS CONTROL
 * ══════════════════════════════════════════════════════════════════════ */

gboolean
cmacs_gowl_spawn_command (const gchar *command, GPid *pid, GError **error)
{
  gchar *socket;
  gchar *xdisplay;
  gchar **argv;
  gchar **envp;
  gchar **token_env;
  GPid child_pid = 0;
  gboolean ok;

  if (cmacs_gowl_compositor == NULL)
    {
      g_set_error_literal (error, G_SPAWN_ERROR, G_SPAWN_ERROR_FAILED,
                           "gowl compositor not running");
      return FALSE;
    }

  if (!g_shell_parse_argv (command, NULL, &argv, error))
    return FALSE;

  /* The two names are the compositor's, copied out under the gowl
     lock; the fork and exec below need no lock, and holding it across
     a spawn would stall the desktop for as long as that takes.
     Nothing in between signals.  */
  cmacs_gowl_lock ();
  socket = g_strdup (gowl_compositor_get_socket_name (cmacs_gowl_compositor));
  xdisplay = g_strdup (
    gowl_compositor_get_xwayland_display (cmacs_gowl_compositor));
  /* An xdg-activation token gowl minted, so that starting a program
     that is already running (a browser, an Emacs client frame) brings
     its window up: an unseated token of the program's own only marks
     it urgent.  Made under the lock -- it touches the compositor.  */
  token_env = gowl_compositor_launch_environ (cmacs_gowl_compositor,
                                              g_new0 (gchar *, 1));
  cmacs_gowl_unlock ();

  /* Build environment: inherit current env, set Wayland hints. */
  {
    gchar **parent_env = g_get_environ ();
    envp = g_environ_setenv (parent_env, "WAYLAND_DISPLAY",
                             socket ? socket : "", TRUE);
    /* Toolkit-specific Wayland hints — ensures Electron, GTK, Qt,
       and SDL apps connect to this compositor's Wayland socket. */
    envp = g_environ_setenv (envp, "ELECTRON_OZONE_PLATFORM_HINT",
                             "wayland", TRUE);
    envp = g_environ_setenv (envp, "MOZ_ENABLE_WAYLAND", "1", TRUE);
    envp = g_environ_setenv (envp, "QT_QPA_PLATFORM", "wayland", TRUE);
    envp = g_environ_setenv (envp, "SDL_VIDEODRIVER", "wayland", TRUE);
    envp = g_environ_setenv (envp, "GDK_BACKEND", "wayland", TRUE);
    /* Point X11 clients at gowl's own XWayland so they get a usable
       DISPLAY inside the session (e.g. raylib/GLFW apps).  Falls back to
       unsetting DISPLAY when gowl has no XWayland, so toolkits prefer
       Wayland and never connect to an inherited parent X server. */
    if (xdisplay != NULL && xdisplay[0] != '\0')
      envp = g_environ_setenv (envp, "DISPLAY", xdisplay, TRUE);
    else
      envp = g_environ_unsetenv (envp, "DISPLAY");
    /* Set the token, or drop a stale one inherited from Emacs's own
       environment.  */
    {
      static const char *const token_vars[] =
        { "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID" };
      size_t i;

      for (i = 0; i < G_N_ELEMENTS (token_vars); i++)
        {
          const gchar *v = g_environ_getenv (token_env, token_vars[i]);

          envp = (v != NULL
                  ? g_environ_setenv (envp, token_vars[i], v, TRUE)
                  : g_environ_unsetenv (envp, token_vars[i]));
        }
    }
  }
  g_strfreev (token_env);
  g_free (socket);
  g_free (xdisplay);

  ok = g_spawn_async (NULL, argv, envp, G_SPAWN_SEARCH_PATH,
                      NULL, NULL, &child_pid, error);
  g_strfreev (argv);
  g_strfreev (envp);


  if (ok && pid != NULL)
    *pid = child_pid;
  return ok;
}

DEFUN ("gowl-spawn", Fgowl_spawn, Sgowl_spawn, 1, 1, 0,
       doc: /* Launch COMMAND as a Wayland client.
Returns the child process PID as an integer. */)
  (Lisp_Object command)
{
  GError *err = NULL;
  GPid child_pid = 0;

  CHECK_STRING (command);
  GOWL_CHECK_RUNNING ();

  if (!cmacs_gowl_spawn_command (SSDATA (command), &child_pid, &err))
    {
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      xsignal1 (Qgowl_error, msg);
    }

  return make_fixnum ((EMACS_INT) child_pid);
}

DEFUN ("gowl-client-border-width",
       Fgowl_client_border_width, Sgowl_client_border_width,
       1, 1, 0,
       doc: /* Return CLIENT border width in pixels. */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  return unbind_to (count, make_fixnum (
    (EMACS_INT) gowl_client_get_border_width (gowl_resolve_client (client))));
}

DEFUN ("gowl-set-client-border-width",
       Fgowl_set_client_border_width, Sgowl_set_client_border_width,
       2, 2, 0,
       doc: /* Set CLIENT border width to WIDTH pixels. */)
  (Lisp_Object client, Lisp_Object width)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  CHECK_FIXNAT (width);
  c = gowl_resolve_client (client);
  gowl_client_set_border_width (c, (guint) XFIXNAT (width));
  /* Keep the active decorator (e.g. roundcorners) in sync with the
     new border width -- gowl_client_set_border_width only touches
     the legacy wlr_scene_rect borders. */
  gowl_compositor_refresh_client_decoration (cmacs_gowl_compositor, c);
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-set-client-visible",
       Fgowl_set_client_visible, Sgowl_set_client_visible,
       2, 2, 0,
       doc: /* Set CLIENT visibility.
Non-nil VISIBLE shows the client, nil hides it. */)
  (Lisp_Object client, Lisp_Object visible)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c = gowl_resolve_client (client);
  gowl_client_set_visible (c, !NILP (visible));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-arrange", Fgowl_arrange, Sgowl_arrange, 0, 0, 0,
       doc: /* Recalculate the tiling layout on the selected monitor.
Reparents floating clients to the float layer and retiles
non-floating clients.  Call this after programmatically changing
a client's floating state. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;

  GOWL_CHECK_RUNNING ();
  /* The focused monitor is looked up under the lock: it comes from
     the live client and monitor lists.  */
  mon = gowl_get_focused_monitor ();
  if (mon != NULL)
    gowl_compositor_arrange (cmacs_gowl_compositor, mon);
  return unbind_to (lock_count, Qnil);
}


DEFUN ("gowl-prefloat-pid", Fgowl_prefloat_pid, Sgowl_prefloat_pid,
       1, 1, 0,
       doc: /* Register PID so its client is floated and hidden on map.
The compositor will make the client floating and invisible when it
first appears, instead of tiling it.  The registration is consumed
on first match.  Used by `gowl-embed' to prevent a visual flash. */)
  (Lisp_Object pid)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (pid);
  gowl_compositor_prefloat_pid (cmacs_gowl_compositor,
                                (pid_t) XFIXNUM (pid));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-pretag-pid", Fgowl_pretag_pid, Sgowl_pretag_pid,
       2, 3, 0,
       doc: /* Register PID so its client maps onto TAGMASK.
When the next client owned by PID first appears, the compositor
places it on the TAGMASK tag set instead of the currently-viewed
tags — so the client never flashes on the active tag.  TAGMASK is an
integer bitmask (bit 0 = tag 1).  Optional MONITOR is a 0-based
monitor index to place the client on (so a tag lands on the monitor
showing it); nil or negative leaves it on the focused monitor.  The
registration is consumed on first match.  Used by
`cmacs-gowl-spawn-in-tag' to launch an application directly into a
tag (workspace) on its monitor. */)
  (Lisp_Object pid, Lisp_Object tagmask, Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  gint mon_idx = -1;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (pid);
  CHECK_FIXNAT (tagmask);
  if (!NILP (monitor))
    {
      CHECK_FIXNUM (monitor);
      mon_idx = (gint) XFIXNUM (monitor);
    }
  gowl_compositor_pretag_pid (cmacs_gowl_compositor,
                              (pid_t) XFIXNUM (pid),
                              (guint32) XFIXNAT (tagmask),
                              mon_idx);
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-reparent-client", Fgowl_reparent_client, Sgowl_reparent_client,
       2, 2, 0,
       doc: /* Move CLIENT scene node to LAYER.
LAYER is an integer index: 0=bg, 1=bottom, 2=tile, 3=float,
4=top, 5=fs, 6=overlay, 7=block. */)
  (Lisp_Object client, Lisp_Object layer)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNAT (layer);
  c = gowl_resolve_client (client);
  gowl_compositor_reparent_client (cmacs_gowl_compositor, c,
                                   (gint) XFIXNAT (layer));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-set-client-embedded", Fgowl_set_client_embedded,
       Sgowl_set_client_embedded, 2, 2, 0,
       doc: /* Mark CLIENT as embedded (non-nil) or unembedded (nil).
Embedded clients are excluded from the tiling arrange pass.
The embedder controls their position, visibility, and scene layer.
An embedded client is also off the taskbars (foreign-toplevel), the
screencast window list and the IPC client list, and cannot go
fullscreen; unembedding puts it back on those lists.  */)
  (Lisp_Object client, Lisp_Object embedded)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  gowl_client_set_embedded (gowl_resolve_client (client),
                            !NILP (embedded));
  return unbind_to (count, Qnil);
}

DEFUN ("gowl-emacs-client", Fgowl_emacs_client, Sgowl_emacs_client,
       0, 0, 0,
       doc: /* Return the GowlClient for Emacs's own frame.
Matches by PID against the compositor's client list.
Skips embedded clients to avoid returning a hijacked surface. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GList *clients;
  GList *l;
  pid_t self_pid;

  GOWL_CHECK_RUNNING ();
  self_pid = getpid ();
  clients = gowl_compositor_get_clients (cmacs_gowl_compositor);
  for (l = clients; l != NULL; l = l->next)
    {
      GowlClient *c = (GowlClient *) l->data;
      if (gowl_client_get_pid (c) == self_pid
          && !gowl_client_get_embedded (c))
        return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (c)));
    }
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-embed-into", Fgowl_embed_into, Sgowl_embed_into,
       2, 2, 0,
       doc: /* Embed CHILD client into PARENT client's scene tree.
CHILD's scene node becomes a child of PARENT's, so it renders
as part of PARENT.  Positions are then parent-relative. */)
  (Lisp_Object child, Lisp_Object parent)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  gowl_compositor_reparent_client_to_client (
    cmacs_gowl_compositor,
    gowl_resolve_client (child),
    gowl_resolve_client (parent));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-position-embedded", Fgowl_position_embedded,
       Sgowl_position_embedded, 5, 5, 0,
       doc: /* Position embedded CLIENT at X, Y with size W x H.
Coordinates are relative to the parent scene tree.
Directly sets the scene node position and sends an XDG configure. */)
  (Lisp_Object client, Lisp_Object x, Lisp_Object y,
   Lisp_Object w, Lisp_Object h)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (x);
  CHECK_FIXNUM (y);
  CHECK_FIXNUM (w);
  CHECK_FIXNUM (h);
  c = gowl_resolve_client (client);
  gowl_compositor_position_embedded (
    cmacs_gowl_compositor, c,
    (gint) XFIXNUM (x), (gint) XFIXNUM (y),
    (gint) XFIXNUM (w), (gint) XFIXNUM (h));
  return unbind_to (lock_count, Qnil);
}


/* ══════════════════════════════════════════════════════════════════════
 * EMBED VIEW — GTK WIDGET INSIDE EMACS FRAME
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-embed-create-view", Fgowl_embed_create_view,
       Sgowl_embed_create_view, 5, 5, 0,
       doc: /* Create an embed view for CLIENT at X, Y with size W x H.
Adds a GtkDrawingArea to the selected frame and renders the Wayland
client's surface into it.  Coordinates are frame-relative pixels.
Signals an error when the selected frame is not a GTK one, such as a
terminal frame.
The client's compositor scene node is disabled — all rendering goes
through the GTK widget.  Returns t on success. */)
  (Lisp_Object client, Lisp_Object x, Lisp_Object y,
   Lisp_Object w, Lisp_Object h)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
#ifdef HAVE_PGTK
  GowlClient *c;
  struct gowl_embed_view *view;
  struct wlr_surface *surface;
  struct frame *f;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (x);
  CHECK_FIXNUM (y);
  CHECK_FIXNUM (w);
  CHECK_FIXNUM (h);

  c = gowl_resolve_client (client);
  f = SELECTED_FRAME ();
  /* Before anything is changed: FRAME_GTK_WIDGET reads the pgtk output
     data, which a terminal or batch frame does not have.  */
  if (!FRAME_LIVE_P (f) || !FRAME_PGTK_P (f) || FRAME_GTK_WIDGET (f) == NULL)
    error ("The selected frame cannot hold an embed view");

  if (embed_views == NULL)
    embed_views = g_hash_table_new (g_direct_hash, g_direct_equal);

  /* Remove existing view for this client, if any. */
  {
    struct gowl_embed_view *old = g_hash_table_lookup (embed_views, c);
    if (old != NULL)
      {
        g_hash_table_remove (embed_views, c);
        gowl_embed_view_free (old);
      }
  }

  view = g_new0 (struct gowl_embed_view, 1);
  view->client = c;
  view->emacs_frame = f;
  view->view_w = (int) XFIXNUM (w);
  view->view_h = (int) XFIXNUM (h);

  /* Disable the compositor scene node — rendering is via GTK. */
  gowl_client_set_visible (c, FALSE);
  gowl_client_set_embedded (c, TRUE);
  gowl_client_set_border_width (c, 0);

  /* Request the client to render at the widget size by sending a
     configure via gowl_compositor_position_embedded. */
  gowl_compositor_position_embedded (cmacs_gowl_compositor, c,
                                     0, 0, view->view_w, view->view_h);

  /* Create the GtkDrawingArea. */
  gowl_embed_view_set_widget (view, gtk_drawing_area_new ());
  gtk_widget_set_app_paintable (view->widget, TRUE);
  gtk_widget_add_events (view->widget,
                         GDK_POINTER_MOTION_MASK
                         | GDK_BUTTON_PRESS_MASK
                         | GDK_BUTTON_RELEASE_MASK
                         | GDK_ENTER_NOTIFY_MASK
                         | GDK_LEAVE_NOTIFY_MASK
                         | GDK_SCROLL_MASK
                         | GDK_SMOOTH_SCROLL_MASK
                         | GDK_KEY_PRESS_MASK
                         | GDK_KEY_RELEASE_MASK);
  gtk_widget_set_can_focus (view->widget, TRUE);
  gtk_widget_set_size_request (view->widget, view->view_w, view->view_h);

  g_signal_connect (view->widget, "draw",
                    G_CALLBACK (gowl_embed_view_draw), view);
  g_signal_connect (view->widget, "event",
                    G_CALLBACK (gowl_embed_view_event), view);

  /* Add to Emacs frame's GtkFixed container. */
  gtk_fixed_put (GTK_FIXED (FRAME_GTK_WIDGET (f)),
                 view->widget,
                 (gint) XFIXNUM (x), (gint) XFIXNUM (y));
  gtk_widget_show (view->widget);

  /* Listen for surface commits to capture new frames. */
  surface = gowl_client_get_wlr_surface (c);
  if (surface != NULL)
    {
      view->commit.notify = gowl_embed_view_on_commit;
      wl_signal_add (&surface->events.commit, &view->commit);
      view->destroy.notify = gowl_embed_view_on_surface_destroy;
      wl_signal_add (&surface->events.destroy, &view->destroy);
    }
  else
    {
      wl_list_init (&view->commit.link);
      wl_list_init (&view->destroy.link);
    }

  g_hash_table_insert (embed_views, c, view);
  return unbind_to (lock_count, Qt);
#else
  error ("gowl-embed-create-view requires PGTK build");
  return unbind_to (lock_count, Qnil);
#endif
}

DEFUN ("gowl-embed-move-view", Fgowl_embed_move_view,
       Sgowl_embed_move_view, 5, 5, 0,
       doc: /* Reposition embed view for CLIENT to X, Y with size W x H.
Coordinates are frame-relative pixels. */)
  (Lisp_Object client, Lisp_Object x, Lisp_Object y,
   Lisp_Object w, Lisp_Object h)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
#ifdef HAVE_PGTK
  GowlClient *c;
  struct gowl_embed_view *view;
  int nw, nh;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (x);
  CHECK_FIXNUM (y);
  CHECK_FIXNUM (w);
  CHECK_FIXNUM (h);

  c = gowl_resolve_client (client);

  if (embed_views == NULL)
    return unbind_to (lock_count, Qnil);

  view = g_hash_table_lookup (embed_views, c);
  if (view == NULL || view->widget == NULL)
    return unbind_to (lock_count, Qnil);

  nw = (int) XFIXNUM (w);
  nh = (int) XFIXNUM (h);

  if (nw <= 0 || nh <= 0)
    {
      /* Hide the widget — do NOT send a 0×0 configure to the client.
         A zero-size XDG configure breaks client rendering permanently.
         The client keeps rendering at its last valid size; the commit
         listener keeps capturing frames so content is ready when we
         show the widget again. */
      gtk_widget_hide (view->widget);
      return unbind_to (lock_count, Qt);
    }

  view->view_w = nw;
  view->view_h = nh;

  gtk_widget_set_size_request (view->widget, nw, nh);
  /* Its own parent, not the frame remembered at creation, which may be
     gone.  */
  {
    GtkWidget *parent = gtk_widget_get_parent (view->widget);

    if (parent != NULL && GTK_IS_FIXED (parent))
      gtk_fixed_move (GTK_FIXED (parent), view->widget,
                      (gint) XFIXNUM (x), (gint) XFIXNUM (y));
  }
  gtk_widget_show (view->widget);
  gtk_widget_queue_allocate (view->widget);

  /* Ask the client to render at the new size. */
  gowl_compositor_position_embedded (cmacs_gowl_compositor, c,
                                     0, 0, nw, nh);

  return unbind_to (lock_count, Qt);
#else
  return unbind_to (lock_count, Qnil);
#endif
}

DEFUN ("gowl-embed-destroy-view", Fgowl_embed_destroy_view,
       Sgowl_embed_destroy_view, 1, 1, 0,
       doc: /* Destroy the embed view for CLIENT.
Removes the GtkDrawingArea and frees resources.
The client's compositor scene node remains disabled. */)
  (Lisp_Object client)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  struct gowl_embed_view *view = NULL;

  /* The destroyed check reads a flag the dispatch thread sets under
     the lock, so it is asked under the lock.  The view is freed after
     it: gowl_embed_view_free takes the lock for the part it shares and
     tears GTK widgets down, which is no work to do holding it.  */
  c = gowl_resolve_client (client);
  if (embed_views != NULL)
    {
      view = g_hash_table_lookup (embed_views, c);
      if (view != NULL)
        g_hash_table_remove (embed_views, c);
    }
  unbind_to (lock_count, Qnil);

  if (view != NULL)
    gowl_embed_view_free (view);
  return Qnil;
}

DEFUN ("gowl-embed-view-p", Fgowl_embed_view_p,
       Sgowl_embed_view_p, 1, 1, 0,
       doc: /* Return t if CLIENT has an active embed view. */)
  (Lisp_Object client)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c = gowl_resolve_client (client);

  if (embed_views == NULL)
    return unbind_to (lock_count, Qnil);

  return unbind_to (lock_count,
                    g_hash_table_lookup (embed_views, c) != NULL
                    ? Qt : Qnil);
}

DEFUN ("gowl-embed-focus", Fgowl_embed_focus,
       Sgowl_embed_focus, 1, 1, 0,
       doc: /* Give keyboard focus to embedded CLIENT.
This allows keyboard input to reach the embedded Wayland client.
Use this to re-enter an embedded client after ESC returned
control to Emacs.  CLIENT is a gowl client object.

Returns nil without moving focus while a keyboard-interactive layer
surface (a launcher such as wofi) holds the keyboard -- taking it
would leave that launcher visible on top of the output and deaf -- and
while the session is locked, when the next thing typed is the
password. */)
  (Lisp_Object client)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c = gowl_resolve_client (client);
  struct wlr_seat *seat;
  struct wlr_surface *surf;
  struct wlr_keyboard *kb;

  if (cmacs_gowl_compositor == NULL)
    error ("gowl compositor not running");
  if (c == NULL)
    error ("Invalid client");

  /* Everything from here reads the seat and the client's surface,
     which the dispatch thread changes, so the lock is taken before
     any of it -- including the grab check.  */
  if (cmacs_gowl_keyboard_is_grabbed ())
    return unbind_to (lock_count, Qnil);

  seat = gowl_compositor_get_wlr_seat (cmacs_gowl_compositor);
  surf = gowl_client_get_wlr_surface (c);
  if (seat == NULL || surf == NULL)
    return unbind_to (lock_count, Qnil);

  kb = wlr_seat_get_keyboard (seat);
  if (kb != NULL)
    wlr_seat_keyboard_notify_enter (seat, surf,
                                    kb->keycodes, kb->num_keycodes,
                                    &kb->modifiers);
  else
    wlr_seat_keyboard_notify_enter (seat, surf, NULL, 0, NULL);

  /* The enter is a protocol event; the release wakes the dispatch
     thread to flush it (cmacs_gowl_unlock).  */
  return unbind_to (lock_count, Qt);
}


DEFUN ("gowl-embed-set-visible", Fgowl_embed_set_visible,
       Sgowl_embed_set_visible, 2, 2, 0,
       doc: /* Set the visibility of the embed view for CLIENT.
VISIBLE non-nil shows the widget, nil hides it.
Use this to hide embeds during workspace/tab switches. */)
  (Lisp_Object client, Lisp_Object visible)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  struct gowl_embed_view *view;
  GtkWidget *widget;

  /* Resolved under the lock (see `gowl-embed-destroy-view'); the
     widget is shown or hidden after it.  Views are freed only on this
     thread, so the widget outlives the release.  */
  c = gowl_resolve_client (client);
  view = embed_views != NULL ? g_hash_table_lookup (embed_views, c) : NULL;
  widget = view != NULL ? view->widget : NULL;
  unbind_to (lock_count, Qnil);

  if (widget == NULL)
    return Qnil;

  if (NILP (visible))
    gtk_widget_hide (widget);
  else
    gtk_widget_show (widget);

  return visible;
}

DEFUN ("gowl-embed-expect-client", Fgowl_embed_expect_client,
       Sgowl_embed_expect_client, 0, 2, 0,
       doc: /* Tell the compositor to embed the next unmapped client.
When a new Wayland client maps and was not caught by the PID-based
prefloat mechanism (e.g. flatpak, sandbox launchers), the compositor
will force-embed it instead of tiling it normally.  The counter is
decremented on each match, so call once per expected embed.

A window the prefloat mechanism embeds (see `gowl-prefloat-pid') uses
up an expectation as well, so a caller may ask for both for the same
program, as `gowl-embed' does.  With PID, the expectation is that
program's: a window the prefloat mechanism embeds for ANOTHER program
leaves it armed (it is used up only by its own program's window, or
by the next window no PID caught).  Without PID any embedded window
uses it up.

Expectations expire TIMEOUT seconds after the last call (default 10,
the default of `gowl-embed-pending-timeout'): a program that never
maps a window must not leave the next unrelated one to be claimed and
hidden.  */)
  (Lisp_Object timeout, Lisp_Object pid)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  double secs = 10.0;
  pid_t p = 0;

  if (!NILP (timeout))
    {
      CHECK_NUMBER (timeout);
      secs = XFLOATINT (timeout);
      if (!(secs > 0.0) || secs > 3600.0)
        xsignal2 (Qargs_out_of_range, timeout, make_fixnum (3600));
    }
  if (!NILP (pid))
    {
      CHECK_FIXNAT (pid);
      if (XFIXNAT (pid) > INT_MAX)
        xsignal2 (Qargs_out_of_range, pid, make_fixnum (INT_MAX));
      p = (pid_t) XFIXNAT (pid);
    }
  /* Full: the oldest expectation goes, it is the likeliest stale.  */
  if (cmacs_embed_pending_count == CMACS_EMBED_PENDING_MAX)
    cmacs_embed_pending_remove (0);
  cmacs_embed_pending_pids[cmacs_embed_pending_count++] = p;
  cmacs_embed_pending_deadline
    = g_get_monotonic_time () + (gint64) (secs * G_USEC_PER_SEC);
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-embed-pending-count", Fgowl_embed_pending_count,
       Sgowl_embed_pending_count, 0, 0, 0,
       doc: /* Return how many `gowl-embed-expect-client' calls are unmet.
Expired expectations count as met (zero).  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  int n = cmacs_embed_pending_count;

  if (n > 0 && g_get_monotonic_time () > cmacs_embed_pending_deadline)
    n = 0;
  return unbind_to (lock_count, make_fixnum (n));
}


/* ══════════════════════════════════════════════════════════════════════
 * MONITOR MANAGEMENT
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-list-monitors", Fgowl_list_monitors, Sgowl_list_monitors,
       0, 0, 0,
       doc: /* Return a list of connected monitor objects. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GList *monitors, *l;
  Lisp_Object result = Qnil;

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);

  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    result = Fcons (cmacs_gobject_wrap (G_OBJECT (l->data)), result);

  return unbind_to (lock_count, Fnreverse (result));
}

DEFUN ("gowl-monitor-count", Fgowl_monitor_count, Sgowl_monitor_count,
       0, 0, 0,
       doc: /* Return the number of connected monitors. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, make_fixnum (0));
  return unbind_to (lock_count, make_fixnum (
    (EMACS_INT)gowl_compositor_get_monitor_count (cmacs_gowl_compositor)));
}

DEFUN ("gowl-focused-monitor", Fgowl_focused_monitor,
       Sgowl_focused_monitor, 0, 0, 0,
       doc: /* Return the currently focused monitor, or nil. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);

  mon = gowl_get_focused_monitor ();
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (mon)));
}

DEFUN ("gowl-find-monitor", Fgowl_find_monitor, Sgowl_find_monitor,
       1, 1, 0,
       doc: /* Return the monitor named NAME, or nil if not found.
NAME is a string such as "eDP-1" or "HDMI-A-1". */)
  (Lisp_Object name)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GList *monitors, *l;
  const gchar *target;

  CHECK_STRING (name);
  GOWL_CHECK_RUNNING ();

  target = SSDATA (name);
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    {
      GowlMonitor *mon = GOWL_MONITOR (l->data);
      const gchar *n = gowl_monitor_get_name (mon);
      if (n != NULL && strcmp (n, target) == 0)
        return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (mon)));
    }
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-monitor-info", Fgowl_monitor_info, Sgowl_monitor_info,
       0, 1, 0,
       doc: /* Return an alist of MONITOR properties.
Keys: name, geometry, mfact, nmaster, tags, layout-symbol,
enabled, scale, transform, current-mode, modes, gone.
MONITOR defaults to the focused monitor.
A monitor object kept past its unplug (a `monitor-removed' handler
runs after the output is gone) is answered safely: `gone' is t, `name'
is the name it had, and the output's own properties are empty. */)
  (Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gint x, y, w, h;
  Lisp_Object result, modes_list, cur_mode_val;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor_for_query (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);

  gowl_monitor_get_geometry (mon, &x, &y, &w, &h);

  /* Build modes list and current-mode under mutex (reads wlr_output). */
  modes_list = Qnil;
  cur_mode_val = Qnil;
  {
    GList *modes, *ml;
    GowlOutputMode *cur;
    gboolean enabled;
    gdouble scale;
    gint transform;

    modes = gowl_monitor_get_modes (mon);
    for (ml = modes; ml != NULL; ml = ml->next)
      {
        GowlOutputMode *m = (GowlOutputMode *)ml->data;
        modes_list = Fcons (list3 (make_fixnum (m->width),
                                   make_fixnum (m->height),
                                   make_fixnum (m->refresh_mhz)),
                            modes_list);
        gowl_output_mode_free (m);
      }
    g_list_free (modes);
    modes_list = Fnreverse (modes_list);

    cur = gowl_monitor_get_current_mode (mon);
    if (cur != NULL)
      {
        cur_mode_val = list3 (make_fixnum (cur->width),
                              make_fixnum (cur->height),
                              make_fixnum (cur->refresh_mhz));
        gowl_output_mode_free (cur);
      }

    enabled = gowl_monitor_get_enabled (mon);
    scale = gowl_monitor_get_scale (mon);
    transform = gowl_monitor_get_transform (mon);

    result = list (
      Fcons (intern_c_string ("name"),
             build_string (gowl_monitor_get_name (mon) ? : "")),
      Fcons (intern_c_string ("geometry"),
             list4 (make_fixnum (x), make_fixnum (y),
                    make_fixnum (w), make_fixnum (h))),
      Fcons (intern_c_string ("mfact"),
             make_float (gowl_monitor_get_mfact (mon))),
      Fcons (intern_c_string ("nmaster"),
             make_fixnum (gowl_monitor_get_nmaster (mon))),
      Fcons (intern_c_string ("tags"),
             make_fixnum ((EMACS_INT)gowl_monitor_get_tags (mon))),
      Fcons (intern_c_string ("layout-symbol"),
             gowl_monitor_get_layout_symbol (mon)
               ? build_string (gowl_monitor_get_layout_symbol (mon))
               : Qnil),
      Fcons (intern_c_string ("enabled"), enabled ? Qt : Qnil),
      Fcons (intern_c_string ("scale"), make_float (scale)),
      Fcons (intern_c_string ("transform"), make_fixnum (transform)),
      Fcons (intern_c_string ("current-mode"), cur_mode_val),
      Fcons (intern_c_string ("modes"), modes_list),
      /* gowl clears the output pointer when the output is unplugged;
         every accessor above then answers "nothing" (nil modes, not
         enabled) instead of reading wlroots memory that is freed. */
      Fcons (intern_c_string ("gone"),
             gowl_monitor_get_wlr_output (mon) == NULL ? Qt : Qnil));
  }

  return unbind_to (lock_count, result);
}

DEFUN ("gowl-monitor-modes", Fgowl_monitor_modes,
       Sgowl_monitor_modes, 0, 1, 0,
       doc: /* Return available modes for MONITOR as a list of triples.
Each element is (WIDTH HEIGHT REFRESH-MHZ).
MONITOR defaults to the focused monitor. */)
  (Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  GList *modes, *l;
  Lisp_Object result = Qnil;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  modes = gowl_monitor_get_modes (mon);

  for (l = modes; l != NULL; l = l->next)
    {
      GowlOutputMode *m = (GowlOutputMode *)l->data;
      result = Fcons (list3 (make_fixnum (m->width),
                             make_fixnum (m->height),
                             make_fixnum (m->refresh_mhz)),
                      result);
      gowl_output_mode_free (m);
    }
  g_list_free (modes);

  return unbind_to (lock_count, Fnreverse (result));
}

DEFUN ("gowl-monitor-current-mode", Fgowl_monitor_current_mode,
       Sgowl_monitor_current_mode, 0, 1, 0,
       doc: /* Return current mode for MONITOR as (WIDTH HEIGHT REFRESH-MHZ).
Returns nil if no mode is set.  MONITOR defaults to focused. */)
  (Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  GowlOutputMode *cur;
  Lisp_Object result;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  cur = gowl_monitor_get_current_mode (mon);

  if (cur == NULL)
    return unbind_to (lock_count, Qnil);

  result = list3 (make_fixnum (cur->width),
                  make_fixnum (cur->height),
                  make_fixnum (cur->refresh_mhz));
  gowl_output_mode_free (cur);
  return unbind_to (lock_count, result);
}

DEFUN ("gowl-set-monitor-mode", Fgowl_set_monitor_mode,
       Sgowl_set_monitor_mode, 3, 4, 0,
       doc: /* Set MONITOR output mode to WIDTH x HEIGHT at REFRESH mHz.
Returns t on success, nil on failure.  MONITOR defaults to focused. */)
  (Lisp_Object width, Lisp_Object height, Lisp_Object refresh,
   Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gboolean ok;

  CHECK_FIXNUM (width);
  CHECK_FIXNUM (height);
  CHECK_FIXNUM (refresh);
  GOWL_CHECK_RUNNING ();

  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  ok = gowl_monitor_set_mode (mon, (gint)XFIXNUM (width),
                               (gint)XFIXNUM (height),
                               (gint)XFIXNUM (refresh));

  return unbind_to (lock_count, ok ? Qt : Qnil);
}

DEFUN ("gowl-monitor-position", Fgowl_monitor_position,
       Sgowl_monitor_position, 0, 1, 0,
       doc: /* Return MONITOR position as (X . Y) cons cell.
MONITOR defaults to focused. */)
  (Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gint x, y;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (count, Qnil);

  gowl_monitor_get_position (mon, &x, &y);
  return unbind_to (count, Fcons (make_fixnum (x), make_fixnum (y)));
}

DEFUN ("gowl-set-monitor-position", Fgowl_set_monitor_position,
       Sgowl_set_monitor_position, 2, 3, 0,
       doc: /* Set MONITOR position to X, Y in layout space.
Returns t on success, nil on failure.  MONITOR defaults to focused. */)
  (Lisp_Object x, Lisp_Object y, Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gboolean ok;

  CHECK_FIXNUM (x);
  CHECK_FIXNUM (y);
  GOWL_CHECK_RUNNING ();

  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  /* Clamped to the IPC's extent rather than truncated to a gint:
     a large fixnum wrapped to an arbitrary position.  */
  ok = gowl_monitor_set_position (mon,
                                   (gint)clip_to_bounds (-32767,
                                                         XFIXNUM (x),
                                                         32767),
                                   (gint)clip_to_bounds (-32767,
                                                         XFIXNUM (y),
                                                         32767));

  return unbind_to (lock_count, ok ? Qt : Qnil);
}

DEFUN ("gowl-monitor-enabled-p", Fgowl_monitor_enabled_p,
       Sgowl_monitor_enabled_p, 0, 1, 0,
       doc: /* Return t if MONITOR is enabled, nil otherwise.
MONITOR defaults to focused. */)
  (Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gboolean enabled;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  enabled = gowl_monitor_get_enabled (mon);

  return unbind_to (lock_count, enabled ? Qt : Qnil);
}

DEFUN ("gowl-set-monitor-enabled", Fgowl_set_monitor_enabled,
       Sgowl_set_monitor_enabled, 1, 2, 0,
       doc: /* Enable or disable MONITOR according to ENABLED.
Returns t on success, nil on failure.  MONITOR defaults to focused. */)
  (Lisp_Object enabled, Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gboolean ok;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  /* With the layout bookkeeping: see gowl_compositor_set_output_enabled.
     The raw gowl_monitor_set_enabled setter kept windows and the selection
     on an output it had switched off.  */
  ok = gowl_compositor_set_output_enabled (cmacs_gowl_compositor, mon,
                                           !NILP (enabled));

  return unbind_to (lock_count, ok ? Qt : Qnil);
}

DEFUN ("gowl-monitor-scale", Fgowl_monitor_scale,
       Sgowl_monitor_scale, 0, 1, 0,
       doc: /* Return the scale factor for MONITOR as a float.
MONITOR defaults to focused. */)
  (Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gdouble scale;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  scale = gowl_monitor_get_scale (mon);

  return unbind_to (lock_count, make_float (scale));
}

DEFUN ("gowl-set-monitor-scale", Fgowl_set_monitor_scale,
       Sgowl_set_monitor_scale, 1, 2, 0,
       doc: /* Set MONITOR scale factor to SCALE.
SCALE is a number from 0.25 to 8 (e.g. 1.0, 1.5, 2.0); anything else
is refused.  Returns t on success, nil on failure.  MONITOR defaults
to focused. */)
  (Lisp_Object scale, Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gboolean ok;

  CHECK_NUMBER (scale);
  GOWL_CHECK_RUNNING ();

  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  ok = gowl_monitor_set_scale (mon, XFLOATINT (scale));

  return unbind_to (lock_count, ok ? Qt : Qnil);
}

DEFUN ("gowl-monitor-transform", Fgowl_monitor_transform,
       Sgowl_monitor_transform, 0, 1, 0,
       doc: /* Return the transform for MONITOR as a symbol.
Possible values: normal, 90, 180, 270, flipped,
flipped-90, flipped-180, flipped-270.
MONITOR defaults to focused. */)
  (Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gint xform;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  xform = gowl_monitor_get_transform (mon);

  switch (xform)
    {
    case 0: return unbind_to (lock_count, Qnormal);
    case 1: return unbind_to (lock_count, Q90);
    case 2: return unbind_to (lock_count, Q180);
    case 3: return unbind_to (lock_count, Q270);
    case 4: return unbind_to (lock_count, Qflipped);
    case 5: return unbind_to (lock_count, Qflipped_90);
    case 6: return unbind_to (lock_count, Qflipped_180);
    case 7: return unbind_to (lock_count, Qflipped_270);
    default: return unbind_to (lock_count, make_fixnum (xform));
    }
}

/* A wl_output transform from Lisp: 0-7, or one of the eight symbols
   the manual documents.  Signals rather than returning an error code,
   since every caller is a DEFUN that would only re-signal.  */
static gint
cmacs_gowl_parse_transform (Lisp_Object transform)
{
  gint xform;

  if (FIXNUMP (transform))
    xform = (gint) XFIXNUM (transform);
  else if (EQ (transform, Qnormal))
    xform = 0;
  else if (EQ (transform, Q90))
    xform = 1;
  else if (EQ (transform, Q180))
    xform = 2;
  else if (EQ (transform, Q270))
    xform = 3;
  else if (EQ (transform, Qflipped))
    xform = 4;
  else if (EQ (transform, Qflipped_90))
    xform = 5;
  else if (EQ (transform, Qflipped_180))
    xform = 6;
  else if (EQ (transform, Qflipped_270))
    xform = 7;
  else
    error ("Invalid transform: must be integer 0-7 or symbol");

  if (xform < 0 || xform > 7)
    error ("Transform must be between 0 and 7");
  return xform;
}

DEFUN ("gowl-set-monitor-transform", Fgowl_set_monitor_transform,
       Sgowl_set_monitor_transform, 1, 2, 0,
       doc: /* Set MONITOR transform to TRANSFORM.
TRANSFORM is an integer 0-7 or a symbol: normal, 90, 180, 270,
flipped, flipped-90, flipped-180, flipped-270.
Returns t on success, nil on failure.  MONITOR defaults to focused. */)
  (Lisp_Object transform, Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gint xform;
  gboolean ok;

  GOWL_CHECK_RUNNING ();

  xform = cmacs_gowl_parse_transform (transform);
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (lock_count, Qnil);
  ok = gowl_monitor_set_transform (mon, xform);

  return unbind_to (lock_count, ok ? Qt : Qnil);
}


/* ══════════════════════════════════════════════════════════════════════
 * TAG OPERATIONS
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-view-tags", Fgowl_view_tags, Sgowl_view_tags, 1, 2, 0,
       doc: /* Switch tag view to TAGMASK on MONITOR.
TAGMASK is an integer bitmask.  MONITOR defaults to focused.
Performs a full dwm view(): shows/hides clients, selects the
monitor, focuses its top client, and re-tiles. */)
  (Lisp_Object tagmask, Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;

  CHECK_FIXNAT (tagmask);
  GOWL_CHECK_RUNNING ();

  mon = gowl_resolve_monitor (monitor);
  if (mon != NULL)
    {
      gowl_compositor_view_tags (cmacs_gowl_compositor, mon,
                                 (guint32)XFIXNAT (tagmask));
    }

  return unbind_to (lock_count, Qnil);
}

/* The bit of the tag with 0-based index TAG, a fixnat; 0 for an index
   past the mask's width, which names no tag.  */
static guint32
gowl_tag_bit (Lisp_Object tag)
{
  return XFIXNAT (tag) < 32 ? 1u << XFIXNAT (tag) : 0;
}

DEFUN ("gowl-toggle-tag-view", Fgowl_toggle_tag_view,
       Sgowl_toggle_tag_view, 1, 2, 0,
       doc: /* Toggle visibility of TAG on MONITOR.
TAG is a 0-based tag index.  MONITOR defaults to focused.  Re-tiles;
the last visible tag stays visible. */)
  (Lisp_Object tag, Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;

  CHECK_FIXNAT (tag);
  GOWL_CHECK_RUNNING ();

  mon = gowl_resolve_monitor (monitor);
  if (mon != NULL)
    {
      /* gowl takes the tag's bit; the index passed as one toggled some
         other tags, or for tag 0 none.  */
      gowl_monitor_toggle_tag (mon, gowl_tag_bit (tag));
      gowl_compositor_arrange (cmacs_gowl_compositor, mon);
    }

  return unbind_to (count, Qnil);
}

DEFUN ("gowl-toggle-client-tag", Fgowl_toggle_client_tag,
       Sgowl_toggle_client_tag, 2, 2, 0,
       doc: /* Toggle TAG bit on CLIENT's tags and re-tile its monitor.
TAG is a 0-based index. */)
  (Lisp_Object client, Lisp_Object tag)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  guint32 tags;

  CHECK_FIXNAT (tag);
  c = gowl_resolve_client (client);

  tags = gowl_client_get_tags (c);
  gowl_client_set_tags (c, tags ^ gowl_tag_bit (tag));
  gowl_arrange_client_monitor (c);

  return unbind_to (count, Qnil);
}

DEFUN ("gowl-tag-info", Fgowl_tag_info, Sgowl_tag_info, 0, 1, 0,
       doc: /* Return tag info for MONITOR as an alist.
Keys: active (visible tags bitmask), count (total tags from config). */)
  (Lisp_Object monitor)
{
  GowlMonitor *mon;
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  mon = gowl_resolve_monitor (monitor);
  config = gowl_compositor_get_config (cmacs_gowl_compositor);

  return unbind_to (count, list2 (
    Fcons (intern_c_string ("active"),
           mon ? make_fixnum ((EMACS_INT)gowl_monitor_get_tags (mon))
               : make_fixnum (0)),
    Fcons (intern_c_string ("count"),
           config ? make_fixnum (gowl_config_get_tag_count (config))
                  : make_fixnum (9))));
}


/* ══════════════════════════════════════════════════════════════════════
 * LAYOUT CONTROL
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-set-mfact", Fgowl_set_mfact, Sgowl_set_mfact, 1, 2, 0,
       doc: /* Set master area factor to MFACT on MONITOR.
MFACT is a float between 0.05 and 0.95.  Re-tiles MONITOR. */)
  (Lisp_Object mfact, Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  double val;

  CHECK_NUMBER (mfact);
  GOWL_CHECK_RUNNING ();

  val = XFLOATINT (mfact);
  if (val < 0.05 || val > 0.95)
    error ("mfact must be between 0.05 and 0.95");

  mon = gowl_resolve_monitor (monitor);
  if (mon != NULL)
    {
      gowl_monitor_set_mfact (mon, val);
      gowl_compositor_arrange (cmacs_gowl_compositor, mon);
    }

  return unbind_to (count, Qnil);
}

DEFUN ("gowl-get-mfact", Fgowl_get_mfact, Sgowl_get_mfact, 0, 1, 0,
       doc: /* Return the master area factor for MONITOR. */)
  (Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (count, Qnil);

  return unbind_to (count, make_float (gowl_monitor_get_mfact (mon)));
}

DEFUN ("gowl-set-nmaster", Fgowl_set_nmaster, Sgowl_set_nmaster,
       1, 2, 0,
       doc: /* Set number of master windows to N on MONITOR, and re-tile it. */)
  (Lisp_Object n, Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;

  CHECK_FIXNUM (n);
  GOWL_CHECK_RUNNING ();

  mon = gowl_resolve_monitor (monitor);
  if (mon != NULL)
    {
      gowl_monitor_set_nmaster (mon, (gint)XFIXNUM (n));
      gowl_compositor_arrange (cmacs_gowl_compositor, mon);
    }

  return unbind_to (count, Qnil);
}

DEFUN ("gowl-get-nmaster", Fgowl_get_nmaster, Sgowl_get_nmaster,
       0, 1, 0,
       doc: /* Return the number of master windows for MONITOR. */)
  (Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (count, Qnil);

  return unbind_to (count, make_fixnum (gowl_monitor_get_nmaster (mon)));
}

DEFUN ("gowl-set-vsplit", Fgowl_set_vsplit, Sgowl_set_vsplit, 1, 2, 0,
       doc: /* Enable vsplit on MONITOR when VSPLIT is non-nil.
Vsplit puts the master row on top and the stack row on the bottom
(the existing window stays on top, new windows underneath).  nil
restores the normal left/right split.  Re-arranges immediately. */)
  (Lisp_Object vsplit, Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon != NULL)
    {
      gowl_monitor_set_vsplit (mon, !NILP (vsplit));
      gowl_compositor_arrange (cmacs_gowl_compositor, mon);
    }
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-get-vsplit", Fgowl_get_vsplit, Sgowl_get_vsplit, 0, 1, 0,
       doc: /* Return non-nil if MONITOR uses the vsplit tile orientation. */)
  (Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (count, Qnil);

  return unbind_to (count, gowl_monitor_get_vsplit (mon) ? Qt : Qnil);
}

DEFUN ("gowl-get-layout", Fgowl_get_layout, Sgowl_get_layout, 0, 1, 0,
       doc: /* Return the current layout symbol string for MONITOR. */)
  (Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  const gchar *sym;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (count, Qnil);

  sym = gowl_monitor_get_layout_symbol (mon);
  return unbind_to (count, sym ? build_string (sym) : Qnil);
}

DEFUN ("gowl-set-layout", Fgowl_set_layout, Sgowl_set_layout, 1, 2, 0,
       doc: /* Set LAYOUT on MONITOR.
LAYOUT is a layout name: \"tile\", \"monocle\", \"tabbed\", \"float\",
\"scrolling\", or any layout a loaded module registered.  See
`gowl-list-layouts'.  Selection applies only to MONITOR's current tag
view; nil means the focused monitor.

Returns t when LAYOUT named a registered layout, nil otherwise.

This used to look for a keybind bound to the requested layout and
dispatch it through the MODULE key path -- which serves module
keybinds, not compositor actions -- and, when no such keybind existed,
build an eval expression and immediately free it without running it.
So it worked only by accident, and reported success either way. */)
  (Lisp_Object layout, Lisp_Object monitor)
{
  specpdl_ref count;
  gboolean changed;

  CHECK_STRING (layout);
  GOWL_CHECK_RUNNING ();

  /* Scoped, not a plain lock/unlock pair: `gowl_resolve_monitor'
     signals on an argument that is not a monitor (an output name such
     as "DP-1", say), and the longjmp went straight past the unlock --
     the mutex stayed held and the dispatch thread blocked on it for
     good, a frozen desktop from one bad argument.  */
  count = cmacs_gowl_lock_scoped ();
  changed = gowl_layout_set (cmacs_gowl_compositor,
                             gowl_resolve_monitor (monitor), SSDATA (layout));
  return unbind_to (count, changed ? Qt : Qnil);
}

DEFUN ("gowl-list-layouts", Fgowl_list_layouts, Sgowl_list_layouts,
       0, 0, 0,
       doc: /* Return the registered layout names, as a list of strings.
All layouts are provided by active plugins. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GList *names, *l;
  Lisp_Object result = Qnil;

  GOWL_CHECK_RUNNING ();

  names = gowl_layout_list (cmacs_gowl_compositor);
  for (l = names; l != NULL; l = l->next)
    result = Fcons (build_string ((const char *) l->data), result);
  g_list_free (names);

  return unbind_to (lock_count, Fnreverse (result));
}

DEFUN ("gowl-cycle-layout", Fgowl_cycle_layout, Sgowl_cycle_layout,
       0, 1, 0,
       doc: /* Move to the next layout, returning its name.
With STEP negative, move backwards.  Wraps at both ends. */)
  (Lisp_Object step)
{
  const gchar *name;
  gint n = 1;

  GOWL_CHECK_RUNNING ();

  if (FIXNUMP (step))
    n = (gint) XFIXNUM (step);

  {
    g_autofree gchar *copy = NULL;
    cmacs_gowl_lock ();
    name = gowl_layout_cycle (cmacs_gowl_compositor, NULL, n);
    copy = g_strdup (name);
    cmacs_gowl_unlock ();
    return copy ? build_string (copy) : Qnil;
  }
}

DEFUN ("gowl-scroll-by", Fgowl_scroll_by, Sgowl_scroll_by, 1, 1, 0,
       doc: /* Scroll the column strip by DX pixels.
Only meaningful in the scrolling layout.  Clamping happens in the
layout, so pushing past either end is harmless. */)
  (Lisp_Object dx)
{
  CHECK_FIXNUM (dx);
  GOWL_CHECK_RUNNING ();

  cmacs_gowl_lock ();
  gowl_compositor_scroll_by (cmacs_gowl_compositor, NULL,
                             (gint) XFIXNUM (dx));
  cmacs_gowl_unlock ();
  return Qt;
}

DEFUN ("gowl-add-keybind", Fgowl_add_keybind, Sgowl_add_keybind,
       2, 4, 0,
       doc: /* Add a keybind.  KEY is a string like \"Super+Return\".
ACTION is a symbol naming a gowl action, or its integer value.  The
symbol names are gowl's own action nicks -- `spawn', `kill-client',
`toggle-float', `toggle-fullscreen', `focus-stack', `move-stack',
`focus-monitor',
`tag-view', `tag-set', `tag-toggle-view', `tag-toggle',
`move-to-monitor', `set-mfact', `inc-nmaster', `set-layout',
`cycle-layout', `set-split', `zoom', `quit', `reload-config',
`ipc-command', `lock', `custom' and `none' -- resolved from the
GowlAction enum itself, so a new action in gowl works here with no
change.  Underscores are accepted in place of hyphens.

Optional ARG is a string argument for the action, e.g. the command for
`spawn' or the Elisp form for `custom'.

Optional DESC is a human-readable description of what the bind does.
It never affects dispatch; `cmacs-gowl-describe-keybinds' and gowl's
MCP `list_keybinds' render it.

KEY is resolved with gowl_keybind_parse, so it accepts any keysym name
xkbcommon knows -- including the modifierless media keys, whose names
all begin \"XF86\".  */)
  (Lisp_Object key, Lisp_Object action, Lisp_Object arg, Lisp_Object desc)
{
  GowlConfig *config;
  guint modifiers, keysym;
  gint action_val;
  const gchar *arg_str = NULL;
  const gchar *desc_str = NULL;
  specpdl_ref count;

  CHECK_STRING (key);
  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");

  if (!gowl_keybind_parse (SSDATA (key), &modifiers, &keysym))
    error ("Invalid key string: %s", SSDATA (key));

  if (FIXNUMP (action))
    action_val = (gint)XFIXNUM (action);
  else if (SYMBOLP (action))
    {
      if (!cmacs_gowl_action_from_name (SSDATA (SYMBOL_NAME (action)),
                                        &action_val))
        error ("Unknown action: %s", SSDATA (SYMBOL_NAME (action)));
    }
  else
    error ("ACTION must be an integer or symbol");

  if (STRINGP (arg))
    arg_str = SSDATA (arg);
  if (STRINGP (desc))
    desc_str = SSDATA (desc);

  gowl_config_add_keybind_full (config, modifiers, keysym,
                                 action_val, arg_str, desc_str);
  gowl_config_add_keybind_full (cmacs_gowl_lisp_record (), modifiers,
                                keysym, action_val, arg_str, desc_str);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-list-keybinds", Fgowl_list_keybinds, Sgowl_list_keybinds,
       0, 0, 0,
       doc: /* Return a list of keybind alists.
Each alist has keys: key, action, arg, desc.

`action' is the action's symbol -- `spawn', `kill-client', ... -- taken
from gowl's own GowlAction enum, so it reads the same way it is written
in `gowl-add-keybind' and in a YAML config.  An action value gowl does
not know (only reachable by passing an integer to `gowl-add-keybind')
comes back as the integer instead.

`desc' is the bind's description, or nil when it was registered without
one.  `cmacs-gowl-describe-keybinds' renders this list.  */)
  (void)
{
  GowlConfig *config;
  GArray *keybinds;
  Lisp_Object result = Qnil;
  guint i;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  /* Held across the whole walk, not re-taken per entry: the array and
     every string in it belong to the config, so releasing the lock
     mid-loop would let a reload free them under the reader.  */
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);

  keybinds = gowl_config_get_keybinds (config);
  for (i = 0; i < keybinds->len; i++)
    {
      GowlKeybindEntry *kb = &g_array_index (keybinds, GowlKeybindEntry, i);
      gchar *key_str = gowl_keybind_to_string (kb->modifiers, kb->keysym);
      const gchar *action_nick = cmacs_gowl_action_to_name (kb->action);
      Lisp_Object entry;

      entry = listn (8,
        Fcons (intern_c_string ("key"),
               build_string (key_str ? key_str : "")),
        /* A symbol when gowl knows the value, else the raw integer --
           losing an unrecognised action entirely would be worse than
           showing a number the caller can look up. */
        Fcons (intern_c_string ("action"),
               action_nick ? intern (action_nick) : make_fixnum (kb->action)),
        Fcons (intern_c_string ("arg"),
               kb->arg ? build_string (kb->arg) : Qnil),
        Fcons (intern_c_string ("desc"),
               kb->desc ? build_string (kb->desc) : Qnil),
        /* The key mode the bind lives in (nil = the default mode) and
           its flags, so a cheatsheet can group a mode's binds and mark
           the ones that work on the lock screen. */
        Fcons (intern_c_string ("mode"),
               kb->mode ? build_string (kb->mode) : Qnil),
        Fcons (intern_c_string ("locked"),
               (kb->flags & GOWL_KEYBIND_FLAG_LOCKED) ? Qt : Qnil),
        Fcons (intern_c_string ("release"),
               (kb->flags & GOWL_KEYBIND_FLAG_RELEASE) ? Qt : Qnil),
        Fcons (intern_c_string ("repeat"),
               (kb->flags & GOWL_KEYBIND_FLAG_NO_REPEAT) ? Qnil : Qt));

      g_free (key_str);
      result = Fcons (entry, result);
    }

  return unbind_to (count, Fnreverse (result));
}

DEFUN ("gowl-run-keybind", Fgowl_run_keybind, Sgowl_run_keybind,
       1, 1, 0,
       doc: /* Run the action bound to KEY, as if the key had been pressed.
KEY is a string like \"Super+Return\" (parsed with gowl_keybind_parse).

This is the compositor's own keybind dispatch, so a `spawn' bind
launches its command and a `custom' bind evaluates its Elisp form.
Note that `gowl-send-key' does NOT do this: injected keys go to the
focused client and never consult the keybind table.

Returns t if a bind matched, nil otherwise. */)
  (Lisp_Object key)
{
  guint modifiers, keysym;
  specpdl_ref count;
  gboolean ran;

  CHECK_STRING (key);
  GOWL_CHECK_RUNNING ();

  if (!gowl_keybind_parse (SSDATA (key), &modifiers, &keysym))
    error ("Invalid key string: %s", SSDATA (key));

  /* A bind runs a whole compositor action -- a layout change, a tag
     switch, a config reload -- exactly what the dispatch thread runs
     under this lock when the key is really pressed.  */
  count = cmacs_gowl_lock_scoped ();
  ran = gowl_compositor_dispatch_keybind (cmacs_gowl_compositor,
                                          modifiers, keysym);
  /* A `reload-config' bind: the dispatch thread would see the new
     config on its next pass; the caller sees it now.  */
  cmacs_gowl_adopt_config (cmacs_gowl_compositor);
  return unbind_to (count, ran ? Qt : Qnil);
}

DEFUN ("gowl-remove-keybind", Fgowl_remove_keybind, Sgowl_remove_keybind,
       1, 1, 0,
       doc: /* Remove every keybind whose key combo is KEY.
KEY is a string like \"Super+p\" (parsed with gowl_keybind_parse).
Action and arg are not matched, so all binds for that combo are
removed -- use this before `gowl-add-keybind' to make a freshly
installed bind authoritative, since gowl dispatches the first
matching entry and an older duplicate would otherwise shadow it.
Returns the number of keybinds removed (an integer). */)
  (Lisp_Object key)
{
  GowlConfig *config;
  guint modifiers, keysym;
  guint removed;
  specpdl_ref count;

  CHECK_STRING (key);
  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");

  if (!gowl_keybind_parse (SSDATA (key), &modifiers, &keysym))
    error ("Invalid key string: %s", SSDATA (key));

  removed = gowl_config_remove_keybind (config, modifiers, keysym);
  cmacs_gowl_record_unbind (modifiers, keysym);
  return unbind_to (count, make_fixnum ((gint)removed));
}

DEFUN ("gowl-clear-keybinds", Fgowl_clear_keybinds, Sgowl_clear_keybinds,
       0, 0, 0,
       doc: /* Remove every keybind from the gowl config.
A config reload does not bring the file's back.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  gowl_config_clear_keybinds (config);
  gowl_config_clear_keybinds (cmacs_gowl_lisp_record ());
  g_array_set_size (cmacs_gowl_lisp_unbound, 0);
  cmacs_gowl_lisp_cleared_keybinds = TRUE;
  return unbind_to (count, Qt);
}


/* ══════════════════════════════════════════════════════════════════════
 * WINDOW RULES
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-add-rule", Fgowl_add_rule, Sgowl_add_rule, 0, 5, 0,
       doc: /* Add a window placement rule.
APP-ID and TITLE are glob patterns (strings or nil).
TAGS is a bitmask, FLOATING is a boolean, MONITOR is an integer (-1 for any). */)
  (Lisp_Object app_id, Lisp_Object title, Lisp_Object tags,
   Lisp_Object floating, Lisp_Object monitor_idx)
{
  GowlConfig *config;
  const gchar *app_str = NULL;
  const gchar *title_str = NULL;
  guint32 tags_val = 0;
  gboolean float_val = FALSE;
  gint mon_val = -1;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");

  if (STRINGP (app_id))   app_str = SSDATA (app_id);
  if (STRINGP (title))    title_str = SSDATA (title);
  if (FIXNATP (tags))     tags_val = (guint32)XFIXNAT (tags);
  if (!NILP (floating))   float_val = TRUE;
  if (FIXNUMP (monitor_idx)) mon_val = (gint)XFIXNUM (monitor_idx);

  gowl_config_add_rule (config, app_str, title_str,
                         tags_val, float_val, mon_val);
  gowl_config_add_rule (cmacs_gowl_lisp_record (), app_str, title_str,
                        tags_val, float_val, mon_val);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-add-rule-full", Fgowl_add_rule_full, Sgowl_add_rule_full,
       0, 8, 0,
       doc: /* Add a window placement rule with every tunable field.
APP-ID and TITLE are pattern strings (or nil).  TAGS is a bitmask.
FLOATING and REGEX are booleans.  MONITOR, WIDTH, HEIGHT are integers
(MONITOR -1 for any; WIDTH/HEIGHT 0 to keep natural size).  When
REGEX is non-nil, APP-ID and TITLE are compiled as PCRE regexes
(GRegex) instead of being matched as shell globs.  For the `sticky'
property and every other field at once, see `gowl-add-rule-entry'.

The rule's `center' flag (center floated match on target monitor)
is always true from this entry point.  Use a YAML `rules:' section
with `center: false' to opt out, or call `gowl-add-rule' for the
minimal legacy form.  */)
  (Lisp_Object app_id, Lisp_Object title, Lisp_Object tags,
   Lisp_Object floating, Lisp_Object monitor_idx, Lisp_Object width,
   Lisp_Object height, Lisp_Object regex)
{
  GowlConfig *config;
  const gchar *app_str = NULL;
  const gchar *title_str = NULL;
  guint32 tags_val = 0;
  gboolean float_val = FALSE;
  gint mon_val = -1;
  gint width_val = 0;
  gint height_val = 0;
  gboolean regex_val = FALSE;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");

  if (STRINGP (app_id))       app_str = SSDATA (app_id);
  if (STRINGP (title))        title_str = SSDATA (title);
  if (FIXNATP (tags))         tags_val = (guint32)XFIXNAT (tags);
  if (!NILP (floating))       float_val = TRUE;
  if (FIXNUMP (monitor_idx))  mon_val = (gint)XFIXNUM (monitor_idx);
  if (FIXNATP (width))        width_val = (gint)XFIXNAT (width);
  if (FIXNATP (height))       height_val = (gint)XFIXNAT (height);
  if (!NILP (regex))          regex_val = TRUE;

  {
    GowlRuleEntry rule;

    /* Not a memset: xwayland 0 means "native Wayland only", so a
       zeroed entry would quietly stop matching X11 windows.  */
    gowl_rule_entry_init (&rule);
    rule.app_id = (gchar *) app_str;
    rule.title = (gchar *) title_str;
    rule.tags = tags_val;
    rule.floating = float_val;
    rule.monitor = mon_val;
    rule.width = width_val;
    rule.height = height_val;
    rule.center = TRUE;
    rule.regex_mode = regex_val;
    rule.sticky = FALSE;
    gowl_config_add_rule_entry (config, &rule);
    gowl_config_add_rule_entry (cmacs_gowl_lisp_record (), &rule);
  }
  return unbind_to (count, Qt);
}

DEFUN ("gowl-add-rule-entry", Fgowl_add_rule_entry, Sgowl_add_rule_entry,
       1, 1, 0,
       doc: /* Add a window rule from ALIST, every field optional.

Matchers: `app-id', `title' and `initial-title' (pattern strings;
`initial-title' matches the title the window had when it mapped, which
is how a terminal is caught before its title follows the shell),
`xwayland' (t for X11 windows only, `wayland' for native only), `pid'
(a process id), `is-floating' and `is-fullscreen' (the state the window
must already be in; absent matches either), and `on-tag' (1-9: apply
only while that tag is the one being viewed).

Properties: `tags' (bitmask), `monitor' (index, -1 for any), `width'
and `height' (pixels for a floated match, 0 for natural), `width-pct'
and `height-pct' (a fraction of the output's usable area, so one rule
fits every screen), `opacity' (a float 0.0-1.0), and the booleans
`floating', `regex', `center' (defaults to t), `sticky' (pin to every
tag of its monitor), `no-focus' (map without taking focus), `focus'
(take it, viewing the tags the rule assigns), `fullscreen', `no-blur',
`no-shadow', `no-anim', `idle-inhibit' (the match keeps the screen
awake while it is mapped) and `confine-pointer' (the pointer is held
inside the window whenever it has the keyboard -- a game; see
`gowl-pointer-confine').

A rule that assigns `tags' does not switch the view to them; use
`focus' when it should.

This is the form with every field a YAML `rules:' entry has.  */)
  (Lisp_Object alist)
{
  GowlConfig *config;
  GowlRuleEntry rule;
  Lisp_Object v;
  specpdl_ref count;

  CHECK_LIST (alist);
  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");

  gowl_rule_entry_init (&rule);
  v = Fcdr (Fassq (intern_c_string ("app-id"), alist));
  if (STRINGP (v)) rule.app_id = SSDATA (v);
  v = Fcdr (Fassq (intern_c_string ("title"), alist));
  if (STRINGP (v)) rule.title = SSDATA (v);
  v = Fcdr (Fassq (intern_c_string ("tags"), alist));
  if (FIXNATP (v)) rule.tags = (guint32) XFIXNAT (v);
  v = Fcdr (Fassq (intern_c_string ("monitor"), alist));
  if (FIXNUMP (v)) rule.monitor = (gint) XFIXNUM (v);
  v = Fcdr (Fassq (intern_c_string ("width"), alist));
  if (FIXNATP (v)) rule.width = (gint) XFIXNAT (v);
  v = Fcdr (Fassq (intern_c_string ("height"), alist));
  if (FIXNATP (v)) rule.height = (gint) XFIXNAT (v);
  rule.floating = !NILP (Fcdr (Fassq (intern_c_string ("floating"), alist)));
  rule.regex_mode = !NILP (Fcdr (Fassq (intern_c_string ("regex"), alist)));
  rule.sticky = !NILP (Fcdr (Fassq (intern_c_string ("sticky"), alist)));
  v = Fassq (intern_c_string ("center"), alist);
  if (!NILP (v))
    rule.center = !NILP (Fcdr (v));

  /* The matchers YAML gained alongside app-id/title.  `xwayland' is
     tri-state -- unset (from gowl_rule_entry_init), X11 only, Wayland
     only.  */
  v = Fcdr (Fassq (intern_c_string ("initial-title"), alist));
  if (STRINGP (v)) rule.initial_title = SSDATA (v);
  v = Fassq (intern_c_string ("xwayland"), alist);
  if (!NILP (v))
    {
      Lisp_Object x = Fcdr (v);
      rule.xwayland = (EQ (x, intern_c_string ("wayland")) || NILP (x)) ? 0 : 1;
    }
  v = Fcdr (Fassq (intern_c_string ("pid"), alist));
  if (FIXNATP (v)) rule.pid = (gint) XFIXNAT (v);
  /* State matchers: tri-state again, so absent is not nil. */
  v = Fassq (intern_c_string ("is-floating"), alist);
  if (!NILP (v)) rule.match_floating = NILP (Fcdr (v)) ? 0 : 1;
  v = Fassq (intern_c_string ("is-fullscreen"), alist);
  if (!NILP (v)) rule.match_fullscreen = NILP (Fcdr (v)) ? 0 : 1;
  v = Fcdr (Fassq (intern_c_string ("on-tag"), alist));
  if (FIXNATP (v))
    {
      EMACS_INT t = XFIXNAT (v);

      if (t < 1 || t > 9)
        error ("Rule on-tag must be a tag, 1 to 9");
      rule.on_tag = (gint) t;
    }

  /* Per-window properties: what the window is, and which effects skip
     it.  The effect flags reach the alpha, blur and animation modules
     through the client's rule flags.  */
  v = Fcdr (Fassq (intern_c_string ("opacity"), alist));
  if (NUMBERP (v))
    {
      double o = XFLOATINT (v);
      if (o < 0.0 || o > 1.0)
        error ("Rule opacity must be between 0.0 and 1.0");
      rule.opacity = o;
    }
  rule.no_focus = !NILP (Fcdr (Fassq (intern_c_string ("no-focus"), alist)));
  rule.fullscreen = !NILP (Fcdr (Fassq (intern_c_string ("fullscreen"), alist)));
  rule.no_blur = !NILP (Fcdr (Fassq (intern_c_string ("no-blur"), alist)));
  rule.no_shadow = !NILP (Fcdr (Fassq (intern_c_string ("no-shadow"), alist)));
  rule.no_anim = !NILP (Fcdr (Fassq (intern_c_string ("no-anim"), alist)));
  rule.idle_inhibit =
    !NILP (Fcdr (Fassq (intern_c_string ("idle-inhibit"), alist)));
  rule.confine_pointer =
    !NILP (Fcdr (Fassq (intern_c_string ("confine-pointer"), alist)));
  rule.focus = !NILP (Fcdr (Fassq (intern_c_string ("focus"), alist)));
  v = Fcdr (Fassq (intern_c_string ("width-pct"), alist));
  if (NUMBERP (v)) rule.width_pct = CLAMP (XFLOATINT (v), 0.0, 1.0);
  v = Fcdr (Fassq (intern_c_string ("height-pct"), alist));
  if (NUMBERP (v)) rule.height_pct = CLAMP (XFLOATINT (v), 0.0, 1.0);

  gowl_config_add_rule_entry (config, &rule);
  gowl_config_add_rule_entry (cmacs_gowl_lisp_record (), &rule);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-remove-rule", Fgowl_remove_rule, Sgowl_remove_rule, 0, 2, 0,
       doc: /* Remove the first window rule matching APP-ID and TITLE literally.
Both arguments are strings or nil; nil matches a rule's nil field.
Returns t if a rule was removed, nil otherwise. */)
  (Lisp_Object app_id, Lisp_Object title)
{
  GowlConfig *config;
  const gchar *app_str = NULL;
  const gchar *title_str = NULL;
  guint removed;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);

  if (STRINGP (app_id))  app_str = SSDATA (app_id);
  if (STRINGP (title))   title_str = SSDATA (title);

  removed = gowl_config_remove_rule (config, app_str, title_str);
  gowl_config_remove_rule (cmacs_gowl_lisp_record (), app_str, title_str);
  return unbind_to (count, removed > 0 ? Qt : Qnil);
}

DEFUN ("gowl-clear-rules", Fgowl_clear_rules, Sgowl_clear_rules, 0, 0, 0,
       doc: /* Remove every window rule from the gowl config. */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  gowl_config_clear_rules (config);
  gowl_config_clear_rules (cmacs_gowl_lisp_record ());
  cmacs_gowl_lisp_cleared_rules = TRUE;
  return unbind_to (count, Qt);
}

DEFUN ("gowl-list-rules", Fgowl_list_rules, Sgowl_list_rules, 0, 0, 0,
       doc: /* Return a list of window rule alists.
Each alist contains: app-id, title, tags, floating, monitor, width,
height, center, regex. */)
  (void)
{
  GowlConfig *config;
  GPtrArray *rules;
  Lisp_Object result = Qnil;
  guint i;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);

  rules = gowl_config_get_rules (config);
  for (i = 0; i < rules->len; i++)
    {
      GowlRuleEntry *r = g_ptr_array_index (rules, i);
      Lisp_Object entry;

      entry = Fcons (Fcons (intern_c_string ("app-id"),
                             r->app_id ? build_string (r->app_id) : Qnil),
                     Fcons (Fcons (intern_c_string ("title"),
                             r->title ? build_string (r->title) : Qnil),
                     Fcons (Fcons (intern_c_string ("tags"),
                             make_fixnum ((EMACS_INT)r->tags)),
                     Fcons (Fcons (intern_c_string ("floating"),
                             r->floating ? Qt : Qnil),
                     Fcons (Fcons (intern_c_string ("monitor"),
                             make_fixnum (r->monitor)),
                     Fcons (Fcons (intern_c_string ("width"),
                             make_fixnum (r->width)),
                     Fcons (Fcons (intern_c_string ("height"),
                             make_fixnum (r->height)),
                     Fcons (Fcons (intern_c_string ("center"),
                             r->center ? Qt : Qnil),
                     Fcons (Fcons (intern_c_string ("regex"),
                             r->regex_mode ? Qt : Qnil),
                            Qnil)))))))));

      result = Fcons (entry, result);
    }

  return unbind_to (count, Fnreverse (result));
}

DEFUN ("gowl-float-toggle", Fgowl_float_toggle, Sgowl_float_toggle,
       0, 0, 0,
       doc: /* Toggle the floating state of the currently focused client.
Reparents the scene node to the FLOAT or TILE layer and re-runs
the layout so neighbouring tiled clients reclaim or yield space.

Returns t if the client was toggled, nil if no client is
focused, and signals an error if the focused client is embedded
(use `cmacs-gowl-embed-release' to free an embedded client). */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  GOWL_CHECK_RUNNING ();
  /* The focused client is the dispatch thread's to change; asked for
     under the lock, and it cannot be freed before the toggle.  */
  c = gowl_compositor_get_focused_client (cmacs_gowl_compositor);
  if (c == NULL)
    return unbind_to (lock_count, Qnil);
  if (gowl_client_get_embedded (c))
    error ("gowl: focused client is embedded; release it first");
  gowl_compositor_set_floating (cmacs_gowl_compositor, c,
                                 !gowl_client_get_floating (c));
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-module-dispatch-key", Fgowl_module_dispatch_key,
       Sgowl_module_dispatch_key, 2, 2, 0,
       doc: /* Synthetically dispatch a key event to all keybind-handler modules.
MODIFIERS is an integer bitmask (Shift=1, Ctrl=4, Alt=8, Super=64).
KEYSYM is the XKB keysym as an integer.  Returns t if any module
consumed the event, nil otherwise.  Useful for testing the
`windowrules' and `dropdown' module keybinds from elisp without
having to press the real key combination.

Example — toggle the first dropdown bound to Super+grave (keysym
0xFE50 on many layouts; use `xev' to find the right one for yours):

    (gowl-module-dispatch-key 64 #x0060)  ; Super + ` (grave) */)
  (Lisp_Object modifiers, Lisp_Object keysym)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  guint mods;
  guint sym;
  gboolean handled;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNAT (modifiers);
  CHECK_FIXNAT (keysym);
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return unbind_to (lock_count, Qnil);
  mods = (guint)XFIXNAT (modifiers);
  sym  = (guint)XFIXNAT (keysym);
  handled = gowl_module_manager_dispatch_key (mgr, mods, sym, TRUE);
  return unbind_to (lock_count, handled ? Qt : Qnil);
}

/* ══════════════════════════════════════════════════════════════════════
 * DROPDOWNS (Guake-style toggleable windows)
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-add-dropdown", Fgowl_add_dropdown, Sgowl_add_dropdown,
       3, 8, 0,
       doc: /* Add a dropdown entry to the gowl config.
NAME is a unique string identifier.  SPAWN-CMD is the shell command
spawned on first toggle.  KEYBIND is a keybind string parsed via
`gowl-keybind-parse' (e.g. \"Super+grave\"), or nil for elisp-only
toggling.  WIDTH-PCT and HEIGHT-PCT are fractions (0.0–1.0) of the
target monitor; WIDTH and HEIGHT are absolute pixel sizes and take
precedence when non-zero.  ANCHOR is a symbol: `top', `bottom',
`left', or `right'.  */)
  (Lisp_Object name, Lisp_Object spawn_cmd, Lisp_Object keybind,
   Lisp_Object width_pct, Lisp_Object height_pct,
   Lisp_Object width, Lisp_Object height, Lisp_Object anchor)
{
  GowlConfig *config;
  const gchar *keybind_str = NULL;
  gdouble wp = 1.0;
  gdouble hp = 2.0 / 3.0;
  gint    wa = 0;
  gint    ha = 0;
  gint    anc = 0;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_STRING (name);
  CHECK_STRING (spawn_cmd);
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");

  if (STRINGP (keybind))  keybind_str = SSDATA (keybind);
  if (FLOATP (width_pct)) wp = XFLOAT_DATA (width_pct);
  else if (FIXNUMP (width_pct)) wp = (gdouble)XFIXNUM (width_pct);
  if (FLOATP (height_pct)) hp = XFLOAT_DATA (height_pct);
  else if (FIXNUMP (height_pct)) hp = (gdouble)XFIXNUM (height_pct);
  if (FIXNATP (width))    wa = (gint)XFIXNAT (width);
  if (FIXNATP (height))   ha = (gint)XFIXNAT (height);

  if (EQ (anchor, intern_c_string ("bottom")))     anc = 1;
  else if (EQ (anchor, intern_c_string ("left")))  anc = 2;
  else if (EQ (anchor, intern_c_string ("right"))) anc = 3;
  else                                              anc = 0;

  gowl_config_add_dropdown (config, SSDATA (name), SSDATA (spawn_cmd),
                             keybind_str, wp, hp, wa, ha, anc);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-remove-dropdown", Fgowl_remove_dropdown,
       Sgowl_remove_dropdown, 1, 1, 0,
       doc: /* Remove the dropdown entry named NAME. */)
  (Lisp_Object name)
{
  GowlConfig *config;
  guint removed;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_STRING (name);
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  removed = gowl_config_remove_dropdown (config, SSDATA (name));
  return unbind_to (count, removed > 0 ? Qt : Qnil);
}

/* Look up the active dropdown module and return it as the
   #GowlDropdownProvider interface.  Returns NULL if the module
   is not loaded, not active, or does not implement the
   interface. */
static GowlDropdownProvider *
cmacs_gowl_find_dropdown_provider (void)
{
  GowlModuleManager *mgr;
  GowlModule        *mod;

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return NULL;
  mod = gowl_module_manager_find_module (mgr, "dropdown");
  if (mod == NULL
      || !GOWL_IS_DROPDOWN_PROVIDER (mod)
      || !gowl_module_get_is_active (mod))
    return NULL;
  return GOWL_DROPDOWN_PROVIDER (mod);
}

DEFUN ("gowl-dropdown-refresh", Fgowl_dropdown_refresh,
       Sgowl_dropdown_refresh, 0, 0, 0,
       doc: /* Refresh the dropdown module from the current gowl config.
Scans the config's dropdown list for any entries not already
registered in the dropdown module and adopts them.  Returns the
number of newly adopted entries, or nil if no dropdown provider
module is loaded. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlDropdownProvider *prov;
  guint                 adopted;

  GOWL_CHECK_RUNNING ();
  /* The provider lookup walks the module list: under the lock.  */
  prov = cmacs_gowl_find_dropdown_provider ();
  if (prov == NULL)
    return unbind_to (lock_count, Qnil);
  adopted = gowl_dropdown_provider_refresh (prov);
  return unbind_to (lock_count, make_fixnum ((EMACS_INT)adopted));
}


DEFUN ("gowl-dropdown-toggle", Fgowl_dropdown_toggle,
       Sgowl_dropdown_toggle, 0, 1, 0,
       doc: /* Toggle the dropdown named NAME.
Finds the first active module implementing `GowlDropdownProvider'
and dispatches the toggle through its interface vfunc.  Returns t
if a matching entry was toggled, nil if the provider or entry is
missing.  Entries added via `gowl-add-dropdown' after module
startup are picked up via the module's config-scan fallback
inside its toggle_by_name implementation.

When NAME is nil or omitted, toggles the first dropdown entry in
the running gowl config — matches `cmacs-gowl-test-dropdown' and
lets callers type `(gowl-dropdown-toggle)' for the common case. */)
  (Lisp_Object name)
{
  GowlDropdownProvider *prov;
  GowlConfig           *config;
  const gchar          *target = NULL;
  gchar                *first_name = NULL;
  specpdl_ref           count;

  GOWL_CHECK_RUNNING ();
  /* Taken before the provider lookup, which walks the module list,
     and held through the config read below and the toggle.  */
  count = cmacs_gowl_lock_scoped ();
  prov = cmacs_gowl_find_dropdown_provider ();
  if (prov == NULL)
    return cmacs_gowl_unbind_to_and_message (
      count, Qnil, g_strdup ("dropdown module not loaded"));
  if (STRINGP (name))
    {
      target = SSDATA (name);
    }
  else
    {
      GPtrArray *arr;
      config = gowl_compositor_get_config (cmacs_gowl_compositor);
      if (config == NULL)
        return unbind_to (count, Qnil);
      arr = gowl_config_get_dropdowns (config);
      if (arr == NULL || arr->len == 0)
        return cmacs_gowl_unbind_to_and_message (
          count, Qnil, g_strdup ("no dropdowns registered in gowl config"));
      {
        GowlDropdownEntry *e = g_ptr_array_index (arr, 0);
        if (e == NULL || e->name == NULL)
          return unbind_to (count, Qnil);
        first_name = g_strdup (e->name);
        target = first_name;
      }
    }
  {
    gboolean toggled;
    toggled = gowl_dropdown_provider_toggle_by_name (prov, target);
    g_free (first_name);
    return unbind_to (count, toggled ? Qt : Qnil);
  }
}

DEFUN ("gowl-list-dropdowns", Fgowl_list_dropdowns, Sgowl_list_dropdowns,
       0, 0, 0,
       doc: /* Return a list of dropdown alists. */)
  (void)
{
  GowlConfig *config;
  GPtrArray *arr;
  Lisp_Object result = Qnil;
  guint i;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  arr = gowl_config_get_dropdowns (config);
  for (i = 0; i < arr->len; i++)
    {
      GowlDropdownEntry *e = g_ptr_array_index (arr, i);
      Lisp_Object entry;
      Lisp_Object anchor_sym;

      switch (e->anchor) {
      case 1: anchor_sym = intern_c_string ("bottom"); break;
      case 2: anchor_sym = intern_c_string ("left"); break;
      case 3: anchor_sym = intern_c_string ("right"); break;
      default: anchor_sym = intern_c_string ("top"); break;
      }

      entry = Fcons (Fcons (intern_c_string ("name"),
                             build_string (e->name)),
               Fcons (Fcons (intern_c_string ("spawn-cmd"),
                             build_string (e->spawn_cmd)),
               Fcons (Fcons (intern_c_string ("keybind"),
                             e->keybind ? build_string (e->keybind) : Qnil),
               Fcons (Fcons (intern_c_string ("width-pct"),
                             make_float (e->width_pct)),
               Fcons (Fcons (intern_c_string ("height-pct"),
                             make_float (e->height_pct)),
               Fcons (Fcons (intern_c_string ("width"),
                             make_fixnum (e->width_abs)),
               Fcons (Fcons (intern_c_string ("height"),
                             make_fixnum (e->height_abs)),
               Fcons (Fcons (intern_c_string ("anchor"), anchor_sym),
                             Qnil))))))));
      result = Fcons (entry, result);
    }
  return unbind_to (count, Fnreverse (result));
}


/* ══════════════════════════════════════════════════════════════════════
 * SESSION MANAGEMENT
 * ══════════════════════════════════════════════════════════════════════ */

/* Resolve a PAM service that actually exists in /etc/pam.d so the
   screenlock can authenticate the unlock.  Prefer the cmacs-installed
   "gowl" profile, then the common system stacks.  Returns a static
   string, or NULL when none is present -- in which case we must refuse
   to lock rather than trap the user on an unopenable screen. */
static const char *
cmacs_gowl_resolve_pam_service (void)
{
  static const char *const candidates[] =
    { "gowl", "system-auth", "login", NULL };
  int i;

  for (i = 0; candidates[i] != NULL; i++)
    {
      g_autofree gchar *path =
        g_strconcat ("/etc/pam.d/", candidates[i], NULL);
      if (g_file_test (path, G_FILE_TEST_EXISTS))
        return candidates[i];
    }
  return NULL;
}

/* Give the screenlock module MGR holds a PAM service and, when IDLE is
   non-NULL, an auto-lock timeout in seconds.  */
static void
cmacs_gowl_configure_screenlock (GowlModuleManager *mgr, const char *pam,
                                 const char *idle)
{
  GHashTable *inner = g_hash_table_new (g_str_hash, g_str_equal);
  GHashTable *outer = g_hash_table_new (g_str_hash, g_str_equal);

  g_hash_table_insert (inner, (gpointer) "pam-service", (gpointer) pam);
  if (idle != NULL)
    g_hash_table_insert (inner, (gpointer) "auto-lock-timeout",
                         (gpointer) idle);
  g_hash_table_insert (outer, (gpointer) "screenlock", inner);
  gowl_module_manager_configure_all (mgr, outer);
  g_hash_table_unref (outer);
  g_hash_table_unref (inner);
}

/* Ensure the `screenlock' lock-handler module is loaded and active, with
   a PAM service that exists.  Returns the service, or NULL with ERROR
   set -- so callers never engage a lock with no handler to draw the
   prompt / take the password, or one no password could open.

   Startup is dispatched only on the first load.  Signals nothing: the
   RPC lock (cmacs-eval-dispatch.c) runs it too, where a longjmp would
   leave the gowl lock held. */
static const char *
cmacs_gowl_ensure_screenlock (GError **error)
{
  GowlModuleManager *mgr;
  GowlModule *mod;
  const char *pam_service;

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    {
      g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_FAILED,
                           "No module manager");
      return NULL;
    }

  /* A working PAM service is required, or the lock could never open. */
  pam_service = cmacs_gowl_resolve_pam_service ();
  if (pam_service == NULL)
    {
      g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND,
                           "Refusing to lock: no PAM service in /etc/pam.d"
                           " (install one: `sudo make install-cmacs-pam')");
      return NULL;
    }

  mod = gowl_module_manager_find_module (mgr, "screenlock");
  if (mod != NULL)
    {
      if (!gowl_module_get_is_active (mod))
        gowl_module_activate (mod);
      return pam_service;
    }

  {
    gchar *so_path = cmacs_gowl_find_module ("screenlock");
    GError *err = NULL;

    if (so_path == NULL)
      {
        g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND,
                             "Cannot lock: screenlock module not found");
        return NULL;
      }
    if (!gowl_module_manager_load_module (mgr, so_path, &err))
      {
        g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_FAILED,
                             err != NULL ? err->message
                             : "could not load screenlock");
        g_clear_error (&err);
        g_free (so_path);
        return NULL;
      }
    g_free (so_path);
  }

  mod = gowl_module_manager_find_module (mgr, "screenlock");
  if (mod == NULL || !GOWL_IS_LOCK_HANDLER (mod))
    {
      g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND,
                           "Cannot lock: no lock handler available");
      return NULL;
    }

  gowl_module_activate (mod);
  /* The module locks by itself after five idle minutes unless told
     otherwise.  cmacs loads it at every start as the fallback, and
     nobody who did not ask for idle locking may get it from that; zero
     would leave it without the timer that a later
     `gowl-configure-screenlock' sets, so the longest one it can hold in
     milliseconds: 24 days without a key or a movement.  */
  cmacs_gowl_configure_screenlock (mgr, pam_service, "2147483");
  if (GOWL_IS_STARTUP_HANDLER (mod))
    gowl_startup_handler_on_startup (GOWL_STARTUP_HANDLER (mod),
                                     cmacs_gowl_compositor);
  return pam_service;
}

/* See the declaration.  Loaded whatever the lock command is: a program
   that is there may still not start, or die each time it does, and the
   module is then what is left.  A failure is only logged; `gowl-lock'
   reports it to whoever asks for a lock.  */
static void
cmacs_gowl_prepare_lock (void)
{
  GError *err = NULL;

  cmacs_gowl_lock ();
  if (cmacs_gowl_compositor != NULL
      && cmacs_gowl_ensure_screenlock (&err) == NULL)
    {
      g_warning ("gowl: no in-process lock to fall back to: %s",
                 err != NULL ? err->message : "unknown error");
      g_clear_error (&err);
    }
  cmacs_gowl_unlock ();
}

void
cmacs_gowl_early_start_lock (void)
{
  GowlConfig *config;

  cmacs_gowl_lock ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config != NULL)
    cmacs_gowl_resolve_lock_command (config);
  cmacs_gowl_prepare_lock ();
  cmacs_gowl_unlock ();
}

/* Whether CMD names a program that is there to be started.  The
   compositor spawns it without a shell and does not say how that went.  */
static gboolean
cmacs_gowl_command_exists (const gchar *cmd)
{
  gchar **argv = NULL;
  gchar *path = NULL;

  if (cmd == NULL || !g_shell_parse_argv (cmd, NULL, &argv, NULL))
    return FALSE;
  path = g_find_program_in_path (argv[0]);
  g_strfreev (argv);
  g_free (path);
  return path != NULL;
}

/* Lock the session the one real way: the configured lock program
   (gowl-lock) when there is one, else the screenlock module with a PAM
   service that exists.  `gowl-lock' and every RPC lock (D-Bus `Lock',
   `emacsctl compositor lock', bacon, podomation) come through here, so
   none of them can produce a lock with no password prompt -- which is
   what setting the compositor's `locked' flag directly did: an opaque
   screen, every key swallowed, and no way back in short of another VT.

   Takes the gowl lock itself (recursive, so a caller may already hold
   it).  Signals nothing; returns FALSE with ERROR set when the session
   could not be locked.  */
gboolean
cmacs_gowl_lock_session (GError **error)
{
  GowlModuleManager *mgr;
  GowlConfig *config;
  const gchar *cmd;
  const char *pam_service;
  GError *fallback_error = NULL;
  gboolean ok = FALSE;

  if (cmacs_gowl_compositor == NULL)
    {
      g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_NOT_INITIALIZED,
                           "Gowl compositor not running");
      return FALSE;
    }

  /* Taken here too (it is recursive, so a caller already holding it
     is fine): the locked state, the config (which the dispatch thread
     REPLACES outright on a reload) and the module set are the dispatch
     thread's.  Every exit below goes through `done'.  */
  cmacs_gowl_lock ();
  if (gowl_compositor_is_locked (cmacs_gowl_compositor))
    {
      ok = TRUE;
      goto done;
    }

  /* Before the program is tried: it is what the compositor falls back
     to when the program does not start.  */
  pam_service = cmacs_gowl_ensure_screenlock (&fallback_error);

  /* The separate program, when there is one.  The compositor spawns it
     and owns the locked state, so there is nothing to wait for here:
     the lock is up when the client takes the session, and
     `gowl-locked-p' (or `cmacs-gowl-lock-changed-functions') says so.

     One that is not there is not a lock.  The compositor then hands
     over to the module, which locks before this returns.  */
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  cmd = config != NULL ? gowl_config_get_lock_command (config) : NULL;
  if (cmd != NULL && cmd[0] != '\0')
    {
      gboolean exists = cmacs_gowl_command_exists (cmd);

      if (exists || pam_service != NULL)
        gowl_compositor_lock_session (cmacs_gowl_compositor);
      ok = exists || gowl_compositor_is_locked (cmacs_gowl_compositor);
      if (!ok)
        g_set_error (error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND,
                     "Cannot lock: the lock program `%s' is not there, "
                     "and the in-process lock did not engage (%s)", cmd,
                     fallback_error != NULL ? fallback_error->message
                     : "it is loaded");
      goto done;
    }

  if (pam_service == NULL)
    {
      g_propagate_error (error, g_steal_pointer (&fallback_error));
      goto done;
    }

  /* Point the screenlock at the resolved service, then engage the lock
     via the handler (draws the password UI; key input is routed to it
     by the compositor's locked-key path). */
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  cmacs_gowl_configure_screenlock (mgr, pam_service, NULL);
  gowl_module_manager_dispatch_lock (mgr, (gpointer) cmacs_gowl_compositor);

  /* Never report success on a half-locked state. */
  ok = gowl_compositor_is_locked (cmacs_gowl_compositor);
  if (!ok)
    g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_FAILED,
                         "Lock handler failed to engage the session");

 done:
  g_clear_error (&fallback_error);
  cmacs_gowl_unlock ();
  return ok;
}

DEFUN ("gowl-lock", Fgowl_lock, Sgowl_lock, 0, 0, "",
       doc: /* Lock the session and ask for your password.

Normally this starts `gowl-lock', a separate program that draws the lock
screen, holds the session through ext-session-lock-v1, and runs PAM in
its own process.  That separation is the point: PAM dlopens arbitrary
modules, and under `emacs --gowl' the compositor IS this Emacs, with an
Elisp evaluator, an MCP server and a D-Bus interface in the same address
space.  A lock program that crashes leaves the session locked -- the
compositor keeps the screen sealed and starts a new one -- where a lock
inside Emacs would take the whole desktop down with it.

Set `cmacs-gowl-lock-command' to nil (or the empty string) to use the
in-process `screenlock' module instead; that path is also taken
automatically when no gowl-lock binary can be found.

This is also what Super+Shift+l and `gowl-msg lock' run, so locking
works on any tag and whatever window has the keyboard -- an Emacs
command alone needs Emacs focused.

Returns t once the session is locked or the lock program was started;
`gowl-locked-p' says when that program has taken the screen.  Signals
`gowl-error' when neither the program nor the module can lock.

Unlock with your account password, or `M-x gowl-unlock' as an
administrative override.  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GError *err = NULL;

  GOWL_CHECK_RUNNING ();

  /* All of it under the gowl lock, from the first question: the
     locked state, the config (which the dispatch thread REPLACES
     outright on a reload) and the module set are the dispatch
     thread's.  Scoped, because a failure signals and the specpdl
     releases the lock on the way out.  */
  if (!cmacs_gowl_lock_session (&err))
    {
      /* Copied out and freed before the signal: a longjmp runs no
         g_auto cleanup.  */
      Lisp_Object msg = build_string (err != NULL ? err->message
                                      : "Could not lock the session");
      g_clear_error (&err);
      xsignal1 (Qgowl_error, msg);
    }
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-unlock", Fgowl_unlock, Sgowl_unlock, 0, 0, "",
       doc: /* Unlock the session (administrative override; no password).

Takes down whatever holds the lock -- a lock client, the screenlock
module, or nothing at all, which is the state a lock program that died
leaves behind -- and opens the session.

It bypasses PAM, so only YOU may run it, from inside the session: an
Emacs command or your own Lisp.  It signals `gowl-error' when called
over any RPC -- D-Bus, MCP, emacsctl, cmacsctl, bacon, podomation --
or on behalf of an agent: anything that can reach those could
otherwise open a locked screen without the password.  gowl's own IPC
socket has no unlock command either.

The refusal is decided in C and no binding in the calling form changes
it.  It also covers what such a form starts on the side or leaves for
later: a timer, a Lisp thread, a GLib callback, a process filter, a hook.
Lisp run from any of those is refused, your own included, and so is
"emacsclient --eval": this is for a command, such as \[execute-extended-command] gowl-unlock.
From another terminal use "loginctl unlock-session".

It does NOT make evaluating Lisp over an RPC safe.  A client that may
do that can advise or redefine a command you will run, and it can call the
compositor's own functions through GObject Introspection.  Nothing here
prevents that; not giving a client `eval' does.

This is the escape hatch for a lock program that is broken; the normal
way out is your password.  */)
  (void)
{
  specpdl_ref count;

  if (cmacs_dispatch_asked_from_aside_p ())
    xsignal1 (Qgowl_error,
              build_string ("gowl-unlock is refused over RPC and for agents; "
                            "unlock with your password at the lock screen"));

  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  gowl_compositor_unlock_session (cmacs_gowl_compositor);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-lock-command", Fgowl_lock_command, Sgowl_lock_command, 0, 0, 0,
       doc: /* Return the program that locks the screen, or nil for none.

nil means the in-process `screenlock' module draws the prompt instead.
See `gowl-set-lock-command'.  */)
  (void)
{
  GowlConfig *config;
  const gchar *cmd;
  specpdl_ref count;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  /* Under the lock, and the string is COPIED under it too: the config
     the dispatch thread replaces on a reload takes its strings with
     it. */
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  cmd = config != NULL ? gowl_config_get_lock_command (config) : NULL;
  if (cmd == NULL || cmd[0] == '\0')
    return unbind_to (count, Qnil);
  return unbind_to (count, build_string (cmd));
}

DEFUN ("gowl-set-lock-command", Fgowl_set_lock_command,
       Sgowl_set_lock_command, 1, 1, 0,
       doc: /* Set COMMAND as the program that locks the screen.

COMMAND is a shell command line, e.g. "gowl-lock -i ~/Pictures/lock.png".
It must speak ext-session-lock-v1 -- gowl-lock and swaylock both do.

nil or "" falls back to the in-process `screenlock' module, which draws
the prompt inside Emacs and runs PAM here.  That is the older
arrangement and it works, but it puts your password and PAM's modules in
the editor's address space; prefer a separate program.

A command that starts with the bare name "gowl-lock" runs the one this
cmacs ships with, on PATH or not.  */)
  (Lisp_Object command)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  if (!NILP (command))
    CHECK_STRING (command);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_lock_command (config,
                                NILP (command) ? "" : SSDATA (command));
  cmacs_gowl_resolve_lock_command (config);
  /* The lock key goes to the compositor, not through here, so what an
     empty command falls back to has to be there before it is pressed. */
  cmacs_gowl_prepare_lock ();
  return unbind_to (count, Qt);
}

DEFUN ("gowl-lock-on-suspend-p", Fgowl_lock_on_suspend_p,
       Sgowl_lock_on_suspend_p, 0, 0, 0,
       doc: /* Return non-nil if the screen locks before the machine sleeps. */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gboolean on;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  on = config != NULL && gowl_config_get_lock_on_suspend (config);
  return unbind_to (count, on ? Qt : Qnil);
}

DEFUN ("gowl-set-lock-on-suspend", Fgowl_set_lock_on_suspend,
       Sgowl_set_lock_on_suspend, 1, 1, 0,
       doc: /* Lock the screen before the machine sleeps when ENABLE is non-nil.

gowl takes a logind delay inhibitor and locks while it holds it, so the
lock is up before the screen goes dark -- merely listening for the
suspend is a race with the kernel that the session loses.

Takes effect immediately: the inhibitor is taken or released, not only
at the next `gowl-start'.  The bus call happens on gowl's logind thread,
so this never waits on the system bus.  Setting the value it already
has does nothing.  */)
  (Lisp_Object enable)
{
  GowlConfig *config;
  specpdl_ref count;
  gboolean on;

  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  /* `cmacs-gowl-mode' sets this at every start, almost always to the
     value it already has.  Applying is cheap and touches logind only
     when the inhibitor's state actually has to change, and then only
     by posting to gowl's bus thread: it used to stop and JOIN that
     thread here, under the gowl lock, freezing the desktop for as long
     as the system bus took.  Applying even an unchanged value keeps
     the inhibitor in step with a config replaced by a reload.  */
  on = !NILP (enable);
  if ((gowl_config_get_lock_on_suspend (config) ? 1 : 0) != (on ? 1 : 0))
    gowl_config_set_lock_on_suspend (config, on);
  gowl_compositor_apply_lock_config (cmacs_gowl_compositor);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-backdrop", Fgowl_backdrop, Sgowl_backdrop, 0, 0, 0,
       doc: /* Return what shows through translucent windows.

One of the symbols `rain', `snow', `leaves', `fizz', `water', `glass',
`blur' or `none'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  GowlBackdropStyle style;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  style = gowl_config_get_backdrop_style (config);
  return unbind_to (count,
                    intern (gowl_config_backdrop_style_name (style)));
}

DEFUN ("gowl-set-backdrop", Fgowl_set_backdrop, Sgowl_set_backdrop, 1, 1, 0,
       doc: /* Choose what shows through translucent windows.

STYLE is one of

  `rain'    a window somebody left out in it: drops that collect, run
            and streak (the CMacs default)
  `snow'    flakes that settle on the glass, melt into beads and run off
  `leaves'  autumn falling past and collecting, until the wind takes it
  `fizz'    a glass of something carbonated, bubbles rising from the
            glass.  `carbonation', `soda' and `bubbles' mean the same
  `water'   refracted through a moving water surface
  `glass'   refracted through the window, as a bevelled slab
  `blur'    the wallpaper, blurred behind the window
  `none'    the desktop, straight through
  `crt'     NOT a backdrop: nothing behind the windows, and the whole
            screen on a cathode ray tube.  Landing here switches the
            tube on and leaving switches it off; see `gowl-set-crt',
            which is the independent switch and can be on beside any
            backdrop

It may also be `next' or `prev' to step through those in order, which is
what \[cmacs-gowl-cycle-backdrop] and Super+Shift+\" do.  `leaves' also
answers to `autumn', `fall' and `leaf'.

Every backdrop module reads this, so the change is immediate and needs no reload:
every window is re-placed here, which is how each of them hears to add
or drop its node.  Returns the style now in force.  */)
  (Lisp_Object style)
{
  GowlBackdropStyle want;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (style);
  name = SSDATA (SYMBOL_NAME (style));

  count = cmacs_gowl_lock_scoped ();
  if (!strcmp (name, "next"))
    gowl_compositor_cycle_backdrop_style (cmacs_gowl_compositor, 1);
  else if (!strcmp (name, "prev"))
    gowl_compositor_cycle_backdrop_style (cmacs_gowl_compositor, -1);
  else if (gowl_config_backdrop_style_from_name (name, &want))
    gowl_compositor_set_backdrop_style (cmacs_gowl_compositor, want);
  else
    {
      unbind_to (count, Qnil);
      error ("Unknown backdrop style: %s "
             "(want rain, snow, leaves, fizz, water, glass, blur, "
             "none, crt, next or prev)",
             name);
    }
  return unbind_to (count,
    intern (gowl_config_backdrop_style_name (
      gowl_compositor_get_backdrop_style (cmacs_gowl_compositor))));
}

DEFUN ("gowl-tag-transition", Fgowl_tag_transition, Sgowl_tag_transition,
       0, 0, 0,
       doc: /* Return the tag transition in force, as a symbol.
A loaded transition's name (`cube', `slide', `sphere', ...), `random'
or `none'.  See `gowl-set-tag-transition'.  */)
  (void)
{
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  return unbind_to (count,
    intern (gowl_compositor_get_tag_transition (cmacs_gowl_compositor)));
}

DEFUN ("gowl-set-tag-transition", Fgowl_set_tag_transition,
       Sgowl_set_tag_transition, 1, 1, 0,
       doc: /* Choose what a tag switch looks like.

NAME is a symbol or string: a loaded transition module's name --
`cube', `slide', `fade', `zoom', `iris', `flip', `pagecurl',
`carousel', `sphere', `burn', `ripple', `pixelate', `glitch', `melt',
`shatter', `explode', `implode' -- or `random' (a different one each
switch) or `none' (instant).  `next' and `prev' step round the loaded
ones with `random' last, which is what Super+: and
\[cmacs-gowl-cycle-tag-transition] do.  A toast names the choice.

Signals an error for a name no loaded module provides.  Returns the
transition now in force.  `gowl-tag-transitions' lists the loaded
ones.  */)
  (Lisp_Object name)
{
  specpdl_ref count;
  const char *want;

  GOWL_CHECK_RUNNING ();
  if (SYMBOLP (name))
    name = SYMBOL_NAME (name);
  CHECK_STRING (name);
  want = SSDATA (name);

  count = cmacs_gowl_lock_scoped ();
  if (!gowl_compositor_set_tag_transition (cmacs_gowl_compositor, want))
    {
      unbind_to (count, Qnil);
      error ("No tag transition `%s' is loaded "
             "(see `gowl-tag-transitions'; also random, none, next, prev)",
             want);
    }
  return unbind_to (count,
    intern (gowl_compositor_get_tag_transition (cmacs_gowl_compositor)));
}

DEFUN ("gowl-tag-transitions", Fgowl_tag_transitions,
       Sgowl_tag_transitions, 0, 0, 0,
       doc: /* Return the loaded tag transitions, as a list of symbols.
In the order Super+: steps through them; `random', the tour's last
stop, is a selection rather than a transition and is not in it.  */)
  (void)
{
  specpdl_ref count;
  gchar **names;
  Lisp_Object out = Qnil;
  gint i, n;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  names = gowl_compositor_list_tag_transitions (cmacs_gowl_compositor);
  n = names != NULL ? (gint) g_strv_length (names) : 0;
  for (i = n - 1; i >= 0; i--)
    out = Fcons (intern (names[i]), out);
  g_strfreev (names);
  return unbind_to (count, out);
}

DEFUN ("gowl-no-fx-apps", Fgowl_no_fx_apps, Sgowl_no_fx_apps, 0, 0, 0,
       doc: /* Return the extra windows that get no effects, as a string.

A comma-separated list of app_ids and process names.  Empty by default:
the names that matter -- steam, steamwebhelper and mutter-devkit -- are
built into the compositor and are not listed here.  See
`gowl-set-no-fx-apps'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *apps;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  apps = gowl_config_get_no_fx_apps (config);
  return unbind_to (count, build_string (apps != NULL ? apps : ""));
}

DEFUN ("gowl-set-no-fx-apps", Fgowl_set_no_fx_apps,
       Sgowl_set_no_fx_apps, 1, 1, 0,
       doc: /* Name APPS that get no window effects.

APPS is a comma-separated string, e.g. "obs,vlc".  Each name is matched
case-insensitively against a window's app_id AND against the command
name of its process and every one of that process's ancestors -- so
naming a launcher covers everything the launcher starts.

A window that matches gets no backdrop, no shadow and no open or close
animation: the same three things the `no-blur', `no-shadow' and
`no-anim' window rules ask for.

This ADDS to a built-in list -- steam, steamwebhelper, mutter-devkit --
which cannot be removed, so games and a nested GNOME session are already
covered.  It is also not the only way in: a process with `GOWL_NO_FX' set
to 1 or true in its environment is covered along with everything it
launches, which needs no configuration at all and is what to put in a
.desktop file's Env= or in front of a command.

Takes effect for windows mapped after this call.  nil or "" leaves only
the built-in names.  */)
  (Lisp_Object apps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  if (!NILP (apps))
    CHECK_STRING (apps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_no_fx_apps (config, NILP (apps) ? "" : SSDATA (apps));
  return unbind_to (count, Qt);
}

DEFUN ("gowl-water-preset", Fgowl_water_preset, Sgowl_water_preset, 0, 0, 0,
       doc: /* Return what kind of water the `water' backdrop shows.

One of the symbols `pool', `fountain', `pond', `sea' or `storm'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  name = gowl_config_get_water_preset (config);
  return unbind_to (count, name != NULL ? intern (name) : Qnil);
}

DEFUN ("gowl-set-water-preset", Fgowl_set_water_preset,
       Sgowl_set_water_preset, 1, 1, 0,
       doc: /* Set what kind of water the `water' backdrop shows.

PRESET is `pool', `fountain', `pond', `sea' or `storm'.  Each is a whole
tuned set rather than a single knob: a pool is almost entirely its
ripples and a sea has none at all, and the numbers in one only mean
anything together.

Takes effect on the next frame the water draws; it does not need a
reload, and it does not switch the backdrop on.  See
`gowl-set-backdrop'.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_water_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown water preset: %s "
             "(want pool, fountain, pond, sea or storm)", name);
    }
  gowl_config_set_water_preset (config, name);
  return unbind_to (count, preset);
}

DEFUN ("gowl-water-fps", Fgowl_water_fps, Sgowl_water_fps, 0, 0, 0,
       doc: /* Return how often the water surface is redrawn, per second.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gint v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_water_fps (config);
  return unbind_to (count, make_fixnum (v));
}

DEFUN ("gowl-set-water-fps", Fgowl_set_water_fps, Sgowl_set_water_fps,
       1, 1, 0,
       doc: /* Set how often the water surface is redrawn, per second.

FPS is 0 to 144; 0 means every frame the output offers.  The water is
one of the two backdrops that never settle, so it is one of the two with
a frame rate: thirty is indistinguishable from sixty on something that
moves as slowly as water, and it halves what the effect costs.

Takes effect on the next frame; it does not need a reload.  */)
  (Lisp_Object fps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (fps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_water_fps (config, (gint) XFIXNUM (fps));
  return unbind_to (count,
                    make_fixnum (gowl_config_get_water_fps (config)));
}

DEFUN ("gowl-rain-fps", Fgowl_rain_fps, Sgowl_rain_fps, 0, 0, 0,
       doc: /* Return how often the rainy pane is redrawn, per second.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gint v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_rain_fps (config);
  return unbind_to (count, make_fixnum (v));
}

DEFUN ("gowl-set-rain-fps", Fgowl_set_rain_fps, Sgowl_set_rain_fps,
       1, 1, 0,
       doc: /* Set how often the rainy pane is redrawn, per second.

FPS is 0 to 144; 0 means every frame the output offers.  The rain is the
dearer of the two animated backdrops per pixel, so this is the knob that
matters most for what it costs.

Takes effect on the next frame; it does not need a reload.  */)
  (Lisp_Object fps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (fps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_rain_fps (config, (gint) XFIXNUM (fps));
  return unbind_to (count,
                    make_fixnum (gowl_config_get_rain_fps (config)));
}

DEFUN ("gowl-set-rain-preset", Fgowl_set_rain_preset,
       Sgowl_set_rain_preset, 1, 1, 0,
       doc: /* Set what kind of rain the `rain' backdrop shows.

PRESET is `mist', `drizzle', `shower', `downpour' or `storm'.  Each is a
whole tuned set rather than a single knob: a mist is almost entirely
resting condensation and a storm is almost entirely water going down the
glass, and the numbers in one only mean anything together.

Takes effect on the next frame the rain draws; it does not need a
reload, and it does not switch the backdrop on.  See
`gowl-set-backdrop'.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_rain_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown rain preset: %s "
             "(want mist, drizzle, shower, downpour or storm)", name);
    }
  gowl_config_set_rain_preset (config, name);
  return unbind_to (count, preset);
}

DEFUN ("gowl-rain-intensity", Fgowl_rain_intensity, Sgowl_rain_intensity,
       0, 0, 0,
       doc: /* Return how hard it is raining, over and above the preset.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gdouble v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_rain_intensity (config);
  return unbind_to (count, make_float (v));
}

DEFUN ("gowl-set-rain-intensity", Fgowl_set_rain_intensity,
       Sgowl_set_rain_intensity, 1, 1, 0,
       doc: /* Set how hard it is raining, over and above the preset.

INTENSITY is a number from 0 to 3; 1.0 is the preset as tuned.  It
scales the three things that together mean "how hard is it raining" --
how many drops there are, how many of them are running down the glass,
and how fast those fall -- and nothing else.

It deliberately leaves the DROP SIZE alone.  Scaling that as well would
not give heavier rain, it would give the same rain on a smaller window.

0.0 is a clean, dry pane, which passes light straight through.  */)
  (Lisp_Object intensity)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (intensity);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_rain_intensity (config, XFLOATINT (intensity));
  return unbind_to (count,
                    make_float (gowl_config_get_rain_intensity (config)));
}

DEFUN ("gowl-fizz-preset", Fgowl_fizz_preset, Sgowl_fizz_preset, 0, 0, 0,
       doc: /* Return how carbonated the `fizz' backdrop is.

One of the symbols `flat', `sparkling', `soda', `seltzer' or
`champagne'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  name = gowl_config_get_fizz_preset (config);
  return unbind_to (count, name != NULL ? intern (name) : Qnil);
}

DEFUN ("gowl-set-fizz-preset", Fgowl_set_fizz_preset,
       Sgowl_set_fizz_preset, 1, 1, 0,
       doc: /* Set how carbonated the `fizz' backdrop is.

PRESET is `flat', `sparkling', `soda', `seltzer' or `champagne'.  Each
is a whole tuned set rather than a single knob: what varies across them
is not mainly how many bubbles there are but how FINE they are and how
fast they go, and a champagne's bubble count at a cola's bubble size is
neither drink.

Takes effect on the next frame it draws; it does not need a reload, and
it does not switch the backdrop on.  See `gowl-set-backdrop'.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_fizz_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown fizz preset: %s (want flat, sparkling, soda, seltzer or champagne)", name);
    }
  gowl_config_set_fizz_preset (config, name);
  return unbind_to (count, preset);
}

DEFUN ("gowl-fizz-intensity", Fgowl_fizz_intensity, Sgowl_fizz_intensity,
       0, 0, 0,
       doc: /* Return how carbonated it is, over and above the preset.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gdouble v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_fizz_intensity (config);
  return unbind_to (count, make_float (v));
}

DEFUN ("gowl-set-fizz-intensity", Fgowl_set_fizz_intensity,
       Sgowl_set_fizz_intensity, 1, 1, 0,
       doc: /* Set how carbonated it is, over and above the preset.

INTENSITY is a number from 0 to 3; 1.0 is the preset as tuned.  It
scales how many nucleation sites there are, how closely they emit, how
many loose bubbles drift between them and how fast they rise -- what
together means "how carbonated is this" -- and nothing else.

It deliberately leaves the BUBBLE SIZE alone.  Scaling that as well
would not give a fizzier drink, it would give the same drink in a
smaller glass.

0.0 is a still drink, which passes light straight through.  */)
  (Lisp_Object intensity)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (intensity);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_fizz_intensity (config, XFLOATINT (intensity));
  return unbind_to (count,
                    make_float (gowl_config_get_fizz_intensity (config)));
}

DEFUN ("gowl-fizz-fps", Fgowl_fizz_fps, Sgowl_fizz_fps, 0, 0, 0,
       doc: /* Return how often the fizz is redrawn, per second.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gint v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_fizz_fps (config);
  return unbind_to (count, make_fixnum (v));
}

DEFUN ("gowl-set-fizz-fps", Fgowl_set_fizz_fps, Sgowl_set_fizz_fps,
       1, 1, 0,
       doc: /* Set how often the fizz is redrawn, per second.

FPS is 0 to 144; 0 means every frame the output offers.  It is a
THROTTLE rather than a target: the pane is redrawn no more often than
this, however fast the output runs.  Lowering it is the cheapest way to
make an animated backdrop cost less.

Takes effect on the next frame; it does not need a reload.  */)
  (Lisp_Object fps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (fps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_fizz_fps (config, (gint) XFIXNUM (fps));
  return unbind_to (count,
                    make_fixnum (gowl_config_get_fizz_fps (config)));
}

DEFUN ("gowl-soap-preset", Fgowl_soap_preset, Sgowl_soap_preset, 0, 0, 0,
       doc: /* Return which preset the `soap' backdrop's film uses.

One of the symbols `fresh', `drifting', `thin', `oil' or `bubble'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  name = gowl_config_get_soap_preset (config);
  return unbind_to (count, name != NULL ? intern (name) : Qnil);
}

DEFUN ("gowl-set-soap-preset", Fgowl_set_soap_preset,
       Sgowl_set_soap_preset, 1, 1, 0,
       doc: /* Set which preset the `soap' backdrop's film uses.

PRESET is `fresh', `drifting', `thin', `oil' or `bubble'.

Each is a whole tuned set rather than a single knob.  What varies across
them is mostly the THICKNESS, which is what decides how many
interference bands are stacked up the pane -- a fresh film has five or
six and a thin one has two.  `oil' is the odd one: a higher refractive
index, no drainage and no pop, which is a slick on water rather than a
bubble.

Takes effect on the next frame it draws; it does not need a reload, and
it does not switch the backdrop on.  See `gowl-set-backdrop'.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_soap_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown soap preset: %s (want fresh, drifting, thin, oil or bubble)", name);
    }
  gowl_config_set_soap_preset (config, name);
  return unbind_to (count, preset);
}

DEFUN ("gowl-soap-intensity", Fgowl_soap_intensity,
       Sgowl_soap_intensity, 0, 0, 0,
       doc: /* Return how much is happening, over and above the preset.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gdouble v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_soap_intensity (config);
  return unbind_to (count, make_float (v));
}

DEFUN ("gowl-set-soap-intensity", Fgowl_set_soap_intensity,
       Sgowl_set_soap_intensity, 1, 1, 0,
       doc: /* Set how much is happening in the soap film, over the preset.

INTENSITY is a number from 0 to 3; 1.0 is the preset as tuned.  It
scales how hard the thin patches churn and how fast they rise.

It deliberately leaves the THICKNESS alone.  Thickness is the colour of
the film -- turning it up does not give a livelier film, it gives one
whose bands are finer than a pixel, which aliases rather than
shimmers.  */)
  (Lisp_Object intensity)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (intensity);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_soap_intensity (config, XFLOATINT (intensity));
  return unbind_to (count,
                    make_float (gowl_config_get_soap_intensity (config)));
}

DEFUN ("gowl-soap-fps", Fgowl_soap_fps, Sgowl_soap_fps, 0, 0, 0,
       doc: /* Return how often the soap film is redrawn, per second.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gint v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_soap_fps (config);
  return unbind_to (count, make_fixnum (v));
}

DEFUN ("gowl-set-soap-fps", Fgowl_set_soap_fps, Sgowl_set_soap_fps,
       1, 1, 0,
       doc: /* Set how often the soap film is redrawn, per second.

FPS is 0 to 144; 0 means every frame the output offers.  It is a
THROTTLE rather than a target, and lowering it is the cheapest way to
make an animated backdrop cost less.

Takes effect on the next frame; it does not need a reload.  */)
  (Lisp_Object fps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (fps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_soap_fps (config, (gint) XFIXNUM (fps));
  return unbind_to (count,
                    make_fixnum (gowl_config_get_soap_fps (config)));
}

DEFUN ("gowl-embers-preset", Fgowl_embers_preset, Sgowl_embers_preset, 0, 0, 0,
       doc: /* Return which preset the fire below the `embers' backdrop uses.

One of the symbols `dying', `embers', `campfire', `forge' or `wildfire'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  name = gowl_config_get_embers_preset (config);
  return unbind_to (count, name != NULL ? intern (name) : Qnil);
}

DEFUN ("gowl-set-embers-preset", Fgowl_set_embers_preset,
       Sgowl_set_embers_preset, 1, 1, 0,
       doc: /* Set which preset the fire below the `embers' backdrop uses.

PRESET is `dying', `embers', `campfire', `forge' or `wildfire'.

Each is a whole tuned set.  What varies most is the TEMPERATURE, which
is the palette: the colour of a spark is the Planckian locus at its
current temperature and its brightness is the fourth power of it, so a
forge at 2900 K is white-hot and a dying fire at 1500 K is a few dull
red flecks.

Takes effect on the next frame it draws; it does not need a reload, and
it does not switch the backdrop on.  See `gowl-set-backdrop'.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_embers_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown embers preset: %s (want dying, embers, campfire, forge or wildfire)", name);
    }
  gowl_config_set_embers_preset (config, name);
  return unbind_to (count, preset);
}

DEFUN ("gowl-embers-intensity", Fgowl_embers_intensity,
       Sgowl_embers_intensity, 0, 0, 0,
       doc: /* Return how much is happening, over and above the preset.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gdouble v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_embers_intensity (config);
  return unbind_to (count, make_float (v));
}

DEFUN ("gowl-set-embers-intensity", Fgowl_set_embers_intensity,
       Sgowl_set_embers_intensity, 1, 1, 0,
       doc: /* Set how much is happening in the embers, over the preset.

INTENSITY is a number from 0 to 3; 1.0 is the preset as tuned.  It
scales how many columns carry sparks, how closely they let them go, and
how fast they rise.

It deliberately leaves the TEMPERATURE alone: that is the colour, not
the amount, and scaling it with an intensity knob would turn a
brightness control into a hue control.  */)
  (Lisp_Object intensity)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (intensity);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_embers_intensity (config, XFLOATINT (intensity));
  return unbind_to (count,
                    make_float (gowl_config_get_embers_intensity (config)));
}

DEFUN ("gowl-embers-fps", Fgowl_embers_fps, Sgowl_embers_fps, 0, 0, 0,
       doc: /* Return how often the embers is redrawn, per second.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gint v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_embers_fps (config);
  return unbind_to (count, make_fixnum (v));
}

DEFUN ("gowl-set-embers-fps", Fgowl_set_embers_fps, Sgowl_set_embers_fps,
       1, 1, 0,
       doc: /* Set how often the embers is redrawn, per second.

FPS is 0 to 144; 0 means every frame the output offers.  It is a
THROTTLE rather than a target, and lowering it is the cheapest way to
make an animated backdrop cost less.

Takes effect on the next frame; it does not need a reload.  */)
  (Lisp_Object fps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (fps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_embers_fps (config, (gint) XFIXNUM (fps));
  return unbind_to (count,
                    make_fixnum (gowl_config_get_embers_fps (config)));
}

DEFUN ("gowl-submerged-preset", Fgowl_submerged_preset, Sgowl_submerged_preset, 0, 0, 0,
       doc: /* Return which preset the water the `submerged' backdrop looks through uses.

One of the symbols `pool', `reef', `lake', `deep' or `murk'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  name = gowl_config_get_submerged_preset (config);
  return unbind_to (count, name != NULL ? intern (name) : Qnil);
}

DEFUN ("gowl-set-submerged-preset", Fgowl_set_submerged_preset,
       Sgowl_set_submerged_preset, 1, 1, 0,
       doc: /* Set which preset the water the `submerged' backdrop looks through uses.

PRESET is `pool', `reef', `lake', `deep' or `murk'.

Each is a whole tuned set, and what varies is mostly the DEPTH and the
three absorption coefficients.  There is no blue tint anywhere in the
effect: water absorbs red about twenty times faster than blue, so the
colour is what survives the trip and the preset is how far that trip
is.  A pool is a metre and a bit of very clear water; `deep' is nine
metres and almost nothing but blue.

Takes effect on the next frame it draws; it does not need a reload, and
it does not switch the backdrop on.  See `gowl-set-backdrop'.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_submerged_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown submerged preset: %s (want pool, reef, lake, deep or murk)", name);
    }
  gowl_config_set_submerged_preset (config, name);
  return unbind_to (count, preset);
}

DEFUN ("gowl-submerged-intensity", Fgowl_submerged_intensity,
       Sgowl_submerged_intensity, 0, 0, 0,
       doc: /* Return how much is happening, over and above the preset.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gdouble v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_submerged_intensity (config);
  return unbind_to (count, make_float (v));
}

DEFUN ("gowl-set-submerged-intensity", Fgowl_set_submerged_intensity,
       Sgowl_set_submerged_intensity, 1, 1, 0,
       doc: /* Set how much is happening in the water, over the preset.

INTENSITY is a number from 0 to 3; 1.0 is the preset as tuned.  It
scales how bright the caustic net is, how much is drifting in the
water, and how fast the surface overhead moves.

It deliberately leaves the DEPTH alone.  Depth is what the absorption
is raised over -- it is the colour of the effect -- and scaling it here
would make a brightness knob change the hue.  */)
  (Lisp_Object intensity)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (intensity);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_submerged_intensity (config, XFLOATINT (intensity));
  return unbind_to (count,
                    make_float (gowl_config_get_submerged_intensity (config)));
}

DEFUN ("gowl-submerged-fps", Fgowl_submerged_fps, Sgowl_submerged_fps, 0, 0, 0,
       doc: /* Return how often the water is redrawn, per second.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gint v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_submerged_fps (config);
  return unbind_to (count, make_fixnum (v));
}

DEFUN ("gowl-set-submerged-fps", Fgowl_set_submerged_fps, Sgowl_set_submerged_fps,
       1, 1, 0,
       doc: /* Set how often the water is redrawn, per second.

FPS is 0 to 144; 0 means every frame the output offers.  It is a
THROTTLE rather than a target, and lowering it is the cheapest way to
make an animated backdrop cost less.

Takes effect on the next frame; it does not need a reload.  */)
  (Lisp_Object fps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (fps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_submerged_fps (config, (gint) XFIXNUM (fps));
  return unbind_to (count,
                    make_fixnum (gowl_config_get_submerged_fps (config)));
}

DEFUN ("gowl-dew-preset", Fgowl_dew_preset, Sgowl_dew_preset, 0, 0, 0,
       doc: /* Return which preset the web the `dew' backdrop draws uses.

One of the symbols `gossamer', `dawn', `heavy', `tattered' or `frostweb'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  name = gowl_config_get_dew_preset (config);
  return unbind_to (count, name != NULL ? intern (name) : Qnil);
}

DEFUN ("gowl-set-dew-preset", Fgowl_set_dew_preset,
       Sgowl_set_dew_preset, 1, 1, 0,
       doc: /* Set which preset the web the `dew' backdrop draws uses.

PRESET is `gossamer', `dawn', `heavy', `tattered' or `frostweb'.

Each is a whole tuned set: the number of radials, how far apart the
turns of the capture spiral are, how big the beads are and how far the
loaded thread sags all move together, because a web with heavy drops on
a fine spiral is not a web.

Takes effect on the next frame it draws; it does not need a reload, and
it does not switch the backdrop on.  See `gowl-set-backdrop'.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_dew_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown dew preset: %s (want gossamer, dawn, heavy, tattered or frostweb)", name);
    }
  gowl_config_set_dew_preset (config, name);
  return unbind_to (count, preset);
}

DEFUN ("gowl-dew-intensity", Fgowl_dew_intensity,
       Sgowl_dew_intensity, 0, 0, 0,
       doc: /* Return how much is happening, over and above the preset.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gdouble v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_dew_intensity (config);
  return unbind_to (count, make_float (v));
}

DEFUN ("gowl-set-dew-intensity", Fgowl_set_dew_intensity,
       Sgowl_set_dew_intensity, 1, 1, 0,
       doc: /* Set how much is happening in the web, over the preset.

INTENSITY is a number from 0 to 3; 1.0 is the preset as tuned.  For a
web it is the WIND: how far it breathes and how fast.

There is nothing else a web does more or less of -- the number of drops
is its structure, and scaling that would give a different web rather
than a livelier one.  */)
  (Lisp_Object intensity)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (intensity);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_dew_intensity (config, XFLOATINT (intensity));
  return unbind_to (count,
                    make_float (gowl_config_get_dew_intensity (config)));
}

DEFUN ("gowl-dew-fps", Fgowl_dew_fps, Sgowl_dew_fps, 0, 0, 0,
       doc: /* Return how often the web is redrawn, per second.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gint v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_dew_fps (config);
  return unbind_to (count, make_fixnum (v));
}

DEFUN ("gowl-set-dew-fps", Fgowl_set_dew_fps, Sgowl_set_dew_fps,
       1, 1, 0,
       doc: /* Set how often the web is redrawn, per second.

FPS is 0 to 144; 0 means every frame the output offers.  It is a
THROTTLE rather than a target, and lowering it is the cheapest way to
make an animated backdrop cost less.

Takes effect on the next frame; it does not need a reload.  */)
  (Lisp_Object fps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (fps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_dew_fps (config, (gint) XFIXNUM (fps));
  return unbind_to (count,
                    make_fixnum (gowl_config_get_dew_fps (config)));
}

DEFUN ("gowl-set-lightning", Fgowl_set_lightning, Sgowl_set_lightning,
       1, 2, 0,
       doc: /* Set how often the `storm' backdrop flashes, and how hard.

RATE is the MEAN seconds between strikes, from 0.5 to 300, and it is a
mean rather than an interval: the gaps are exponential around it, so
some come almost together and some leave a long wait.  A fixed interval
is half of what gives a fake storm away.

POWER, if given, is how bright a flash gets; 1.0 is the tuned strength
and 0 switches the flash off while leaving the rain.

The `storm' backdrop is the `rain' backdrop with this switched on, so
these settings reach both.  */)
  (Lisp_Object rate, Lisp_Object power)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (rate);
  if (!NILP (power))
    CHECK_NUMBER (power);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_rain_lightning_rate (config, XFLOATINT (rate));
  if (!NILP (power))
    gowl_config_set_rain_lightning_power (config, XFLOATINT (power));
  return unbind_to (count,
                    make_float (gowl_config_get_rain_lightning_rate (config)));
}

DEFUN ("gowl-set-bokeh", Fgowl_set_bokeh, Sgowl_set_bokeh, 1, 2, 0,
       doc: /* Set the `bokeh' backdrop's lens.

RADIUS is the defocus disc in pixels, 0 to 200.  BLADES, if given, is
how many aperture blades the lens has: 3 to 12 makes every out-of-focus
highlight that shape, and under 3 is a circle, which is a lens wide
open.

Bokeh is the blur module's other kernel, so it costs what the blur
costs: one pass over one output-sized picture per tag switch, and
nothing per frame.  */)
  (Lisp_Object radius, Lisp_Object blades)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (radius);
  if (!NILP (blades))
    CHECK_FIXNUM (blades);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_bokeh_radius (config, XFLOATINT (radius));
  if (!NILP (blades))
    gowl_config_set_bokeh_blades (config, (gint) XFIXNUM (blades));
  return unbind_to (count,
                    make_float (gowl_config_get_bokeh_radius (config)));
}

/* ── The system tray ─────────────────────────────────────────────── */

/*
 * gowl owns the StatusNotifierItem register (deps/gowl, src/tray) and
 * these hand it to Lisp.  cmacs-tray.el used to BE the register --- the
 * watcher, the host and the item table, in Elisp over dbus.el --- and is
 * now a reader of this one, because the bus allows exactly one watcher
 * per machine and a cmacs running inside gowl would otherwise have been
 * two of them in one process.
 */

static Lisp_Object
cmacs_gowl_tray_menu_to_lisp (const GowlTrayMenuItem *node)
{
  Lisp_Object kids = Qnil;
  Lisp_Object plist = Qnil;
  guint i;

  if (node == NULL)
    return Qnil;

  if (node->children != NULL)
    {
      for (i = node->children->len; i > 0; i--)
        {
          const GowlTrayMenuItem *kid =
            g_ptr_array_index (node->children, i - 1);

          kids = Fcons (cmacs_gowl_tray_menu_to_lisp (kid), kids);
        }
    }

  plist = Fcons (kids, plist);
  plist = Fcons (intern_c_string (":children"), plist);
  plist = Fcons (node->toggle_state == 1 ? Qt : Qnil, plist);
  plist = Fcons (intern_c_string (":checked"), plist);
  plist = Fcons (node->is_separator ? Qt : Qnil, plist);
  plist = Fcons (intern_c_string (":separator"), plist);
  plist = Fcons (node->enabled ? Qt : Qnil, plist);
  plist = Fcons (intern_c_string (":enabled"), plist);
  plist = Fcons (node->label != NULL ? build_string (node->label) : Qnil,
                 plist);
  plist = Fcons (intern_c_string (":label"), plist);
  plist = Fcons (make_fixnum (node->id), plist);
  plist = Fcons (intern_c_string (":id"), plist);
  return plist;
}

DEFUN ("gowl-set-tray", Fgowl_set_tray, Sgowl_set_tray, 1, 1, 0,
       doc: /* Make gowl the machine's tray register, or stop.

ON nil stops; anything else starts.  Returns non-nil when gowl owns the
register afterwards --- which is NOT the same as ON being non-nil: gowl
never takes `org.kde.StatusNotifierWatcher' from another tray and never
queues for it, so a desktop that already has one keeps it and this
returns nil.  Two watchers on one bus is how applications end up
registered with the one nobody is displaying.  */)
  (Lisp_Object on)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  gowl_compositor_set_tray (cmacs_gowl_compositor, !NILP (on));
  return unbind_to (lock_count, gowl_tray_is_serving (gowl_tray_get_default ()) ? Qt : Qnil);
}

DEFUN ("gowl-set-force-seat-keyboard", Fgowl_set_force_seat_keyboard,
       Sgowl_set_force_seat_keyboard, 1, 1, 0,
       doc: /* Advertise a keyboard on the seat always, or only when one exists.

ON non-nil makes the seat offer `wl_keyboard' whether or not any
keyboard is attached; nil goes back to automatic, where it is offered
while a physical keyboard, a device claimed by an input remapper, or a
client's virtual keyboard (an on-screen keyboard, wtype) exists.

Forcing it is for a session with no keyboard that hosts ordinary
applications -- a tablet, a headset, a headless session: a toolkit binds
`wl_keyboard' only while the capability is there, and learns that its
window has focus, and so enables its text field, from the keyboard's
enter event.  It invents no device.

The environment variable GOWL_SEAT_KEYBOARD (`always' or `auto')
overrides the setting.  Returns non-nil when the seat advertises a
keyboard afterwards.  */)
  (Lisp_Object on)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  gowl_compositor_set_force_seat_keyboard (cmacs_gowl_compositor,
                                           !NILP (on));
  return unbind_to (lock_count,
                    gowl_compositor_seat_has_keyboard (cmacs_gowl_compositor)
                    ? Qt : Qnil);
}

DEFUN ("gowl-seat-has-keyboard-p", Fgowl_seat_has_keyboard_p,
       Sgowl_seat_has_keyboard_p, 0, 0, 0,
       doc: /* Return non-nil while the seat advertises a keyboard.
That is: a physical keyboard is attached, an input remapper holds one,
a client has created a virtual keyboard, or the capability is forced
on (`gowl-set-force-seat-keyboard').  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  return unbind_to (lock_count,
                    gowl_compositor_seat_has_keyboard (cmacs_gowl_compositor)
                    ? Qt : Qnil);
}

DEFUN ("gowl-tray-serving-p", Fgowl_tray_serving_p, Sgowl_tray_serving_p,
       0, 0, 0,
       doc: /* Return non-nil while gowl owns the tray register.

gowl claims `org.kde.StatusNotifierWatcher' when `cmacs-gowl-tray' is
on.  It never takes the name from another tray and never queues for it,
so this is nil on a desktop that already has one -- a GNOME session with
the AppIndicator extension, say -- and the items below belong to that
one instead.  */)
  (void)
{
  return gowl_tray_is_serving (gowl_tray_get_default ()) ? Qt : Qnil;
}

DEFUN ("gowl-tray-items", Fgowl_tray_items, Sgowl_tray_items, 0, 0, 0,
       doc: /* Return the registered tray items, oldest first.

Each is a plist:

  :key      what every other function here takes to name this item
  :id       the application's own short name
  :title    its human-readable name
  :status   "Active", "Passive" or "NeedsAttention"
  :icon     the themed icon name, or nil
  :tooltip  the tooltip's title, or nil
  :menu     non-nil when the item offers a menu
  :serial   bumped whenever anything above changes

No icon PIXELS: an item's icon may be raw ARGB that only a renderer
wants, and the point of this list is the half that is text.  */)
  (void)
{
  GPtrArray  *items;
  Lisp_Object result = Qnil;
  guint       i;

  items = gowl_tray_dup_items (gowl_tray_get_default ());
  if (items == NULL)
    return Qnil;

  for (i = items->len; i > 0; i--)
    {
      const GowlTrayItem *it = g_ptr_array_index (items, i - 1);
      Lisp_Object plist = Qnil;

      plist = Fcons (make_uint (it->serial), plist);
      plist = Fcons (intern_c_string (":serial"), plist);
      plist = Fcons (it->menu_path != NULL ? Qt : Qnil, plist);
      plist = Fcons (intern_c_string (":menu"), plist);
      plist = Fcons (it->tooltip != NULL ? build_string (it->tooltip) : Qnil,
                     plist);
      plist = Fcons (intern_c_string (":tooltip"), plist);
      plist = Fcons (it->icon_name != NULL ? build_string (it->icon_name)
                                           : Qnil, plist);
      plist = Fcons (intern_c_string (":icon"), plist);
      plist = Fcons (it->status != NULL ? build_string (it->status) : Qnil,
                     plist);
      plist = Fcons (intern_c_string (":status"), plist);
      plist = Fcons (it->title != NULL ? build_string (it->title) : Qnil,
                     plist);
      plist = Fcons (intern_c_string (":title"), plist);
      plist = Fcons (it->id != NULL ? build_string (it->id) : Qnil, plist);
      plist = Fcons (intern_c_string (":id"), plist);
      plist = Fcons (it->key != NULL ? build_string (it->key) : Qnil, plist);
      plist = Fcons (intern_c_string (":key"), plist);

      result = Fcons (plist, result);
    }
  g_ptr_array_unref (items);
  return result;
}

DEFUN ("gowl-tray-activate", Fgowl_tray_activate, Sgowl_tray_activate,
       1, 3, 0,
       doc: /* Activate the tray item KEY, as a click on its icon would.

For nearly every application this means "show me your window".  X and Y,
if given, are where on screen the click was; applications use them to
place their own windows and menus.

Returns immediately: the call is made on gowl's bus thread, because an
application that has stopped answering must not be able to stall the
editor.  */)
  (Lisp_Object key, Lisp_Object x, Lisp_Object y)
{
  CHECK_STRING (key);
  if (!NILP (x))
    CHECK_FIXNUM (x);
  if (!NILP (y))
    CHECK_FIXNUM (y);
  gowl_tray_activate (gowl_tray_get_default (), SSDATA (key),
                      NILP (x) ? 0 : (gint) XFIXNUM (x),
                      NILP (y) ? 0 : (gint) XFIXNUM (y));
  return Qt;
}

DEFUN ("gowl-tray-secondary-activate", Fgowl_tray_secondary_activate,
       Sgowl_tray_secondary_activate, 1, 3, 0,
       doc: /* Secondary-activate the tray item KEY -- a middle click.

What that means is entirely the application's business.  */)
  (Lisp_Object key, Lisp_Object x, Lisp_Object y)
{
  CHECK_STRING (key);
  if (!NILP (x))
    CHECK_FIXNUM (x);
  if (!NILP (y))
    CHECK_FIXNUM (y);
  gowl_tray_secondary_activate (gowl_tray_get_default (), SSDATA (key),
                                NILP (x) ? 0 : (gint) XFIXNUM (x),
                                NILP (y) ? 0 : (gint) XFIXNUM (y));
  return Qt;
}

DEFUN ("gowl-tray-context-menu", Fgowl_tray_context_menu,
       Sgowl_tray_context_menu, 1, 3, 0,
       doc: /* Ask the tray item KEY to show its own context menu.

Not the same as `gowl-tray-menu': this asks the APPLICATION to put a
menu on screen itself, which most of them do not implement under
Wayland.  `gowl-tray-menu' reads the menu and lets the caller draw
it, which is what the bar widget does.  */)
  (Lisp_Object key, Lisp_Object x, Lisp_Object y)
{
  CHECK_STRING (key);
  if (!NILP (x))
    CHECK_FIXNUM (x);
  if (!NILP (y))
    CHECK_FIXNUM (y);
  gowl_tray_context_menu (gowl_tray_get_default (), SSDATA (key),
                          NILP (x) ? 0 : (gint) XFIXNUM (x),
                          NILP (y) ? 0 : (gint) XFIXNUM (y));
  return Qt;
}

DEFUN ("gowl-tray-menu-refresh", Fgowl_tray_menu_refresh,
       Sgowl_tray_menu_refresh, 1, 1, 0,
       doc: /* Ask the tray item KEY for its menu.

Asynchronous, and it has to happen before `gowl-tray-menu' has anything
to return: dbusmenu's contract is that the host says it is about to show
the menu, and an application that builds its menu on demand builds it
then.  */)
  (Lisp_Object key)
{
  CHECK_STRING (key);
  gowl_tray_menu_refresh (gowl_tray_get_default (), SSDATA (key));
  return Qt;
}

DEFUN ("gowl-tray-menu", Fgowl_tray_menu, Sgowl_tray_menu, 1, 1, 0,
       doc: /* Return the tray item KEY's menu as it was last read.

A tree.  Each row is a plist:

  :id         what `gowl-tray-menu-click' takes
  :label      the text, with GTK's mnemonic underscores removed
  :enabled    nil for a greyed row, which must not be acted on
  :separator  non-nil for a rule rather than a row
  :checked    non-nil for a ticked checkbox or radio
  :children   a list of the same, for a submenu

nil when the item has no menu or none has been read yet; see
`gowl-tray-menu-refresh'.  */)
  (Lisp_Object key)
{
  GowlTrayMenuItem *root;
  Lisp_Object       out;

  CHECK_STRING (key);
  root = gowl_tray_dup_menu (gowl_tray_get_default (), SSDATA (key));
  if (root == NULL)
    return Qnil;
  out = cmacs_gowl_tray_menu_to_lisp (root);
  gowl_tray_menu_item_free (root);
  return out;
}

DEFUN ("gowl-tray-menu-click", Fgowl_tray_menu_click, Sgowl_tray_menu_click,
       2, 2, 0,
       doc: /* Tell the tray item KEY that its menu row ID was chosen.

ID comes from `gowl-tray-menu'.  */)
  (Lisp_Object key, Lisp_Object id)
{
  CHECK_STRING (key);
  CHECK_FIXNUM (id);
  gowl_tray_menu_clicked (gowl_tray_get_default (), SSDATA (key),
                          (gint) XFIXNUM (id));
  return Qt;
}

/* ══════════════════════════════════════════════════════════════════════
 * THE MENU
 *
 * gowl keeps one tree of everything the session can be told to do, read
 * from menu.yaml, and draws it as a card with modules/menu.  These are
 * the SAME tree from Lisp: `cmacs-gowl-menu' renders it with
 * completing-read, which is the version that works in a terminal frame,
 * over emacsclient from another machine and under --lrg, where a card
 * drawn by the compositor is not reachable.
 *
 * Two front ends over one model is the only arrangement in which the two
 * cannot disagree about what the menu contains.
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-menu-available-p", Fgowl_menu_available_p,
       Sgowl_menu_available_p, 0, 0, 0,
       doc: /* Return non-nil when gowl has a menu tree loaded.

Nil means menu.yaml was not found, which is a machine gowl was not
installed on rather than an error: the Lisp menu falls back to its own
tree.  */)
  (void)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  return unbind_to (count, (gowl_menu_n_entries (gowl_menu_get_default ()) > 0
                           ? Qt : Qnil));
}

DEFUN ("gowl-menu-source", Fgowl_menu_source, Sgowl_menu_source, 0, 0, 0,
       doc: /* Return the file or files the menu tree was read from.  */)
  (void)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  const gchar *source = gowl_menu_get_source (gowl_menu_get_default ());

  return unbind_to (count, source != NULL ? build_string (source) : Qnil);
}

DEFUN ("gowl-menu-reload", Fgowl_menu_reload, Sgowl_menu_reload, 0, 0, 0,
       doc: /* Re-read menu.yaml and the user's overlay.

Returns the number of entries now in the tree, or signals when neither
file could be read.  */)
  (void)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GError *error = NULL;

  if (!gowl_menu_load (gowl_menu_get_default (), &error))
    {
      Lisp_Object message
        = build_string (error != NULL ? error->message : "no menu found");

      g_clear_error (&error);
      xsignal1 (Qerror, message);
    }
  return unbind_to (count, make_fixnum (gowl_menu_n_entries (
                             gowl_menu_get_default ())));
}

DEFUN ("gowl-menu-resolve", Fgowl_menu_resolve, Sgowl_menu_resolve, 1, 1, 0,
       doc: /* Return the route ROUTE names.

Accepts an alias, any case, and underscores for dashes.  An unknown
string comes back unchanged, so a caller can report what was asked for
rather than silently opening the top of the menu.  */)
  (Lisp_Object route)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  gchar      *resolved;
  Lisp_Object result;

  CHECK_STRING (route);
  resolved = gowl_menu_resolve (gowl_menu_get_default (), SSDATA (route));
  result = build_string (resolved != NULL ? resolved : "root");
  g_free (resolved);
  return unbind_to (count, result);
}

DEFUN ("gowl-menu-title", Fgowl_menu_title, Sgowl_menu_title, 0, 1, 0,
       doc: /* Return the header text for ROUTE, or for the top of the menu.  */)
  (Lisp_Object route)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  gchar      *title;
  Lisp_Object result;

  if (!NILP (route))
    CHECK_STRING (route);
  title = gowl_menu_get_title (gowl_menu_get_default (),
                               NILP (route) ? NULL : SSDATA (route));
  result = build_string (title != NULL ? title : "Menu");
  g_free (title);
  return unbind_to (count, result);
}

DEFUN ("gowl-menu-items", Fgowl_menu_items, Sgowl_menu_items, 0, 2, 0,
       doc: /* Return the rows under ROUTE, or the top of the menu.

With SEARCH, return every matching row in the whole tree instead, best
first --- the same global search the on-screen card does, so typing
finds the same thing in both.

Each row is a plist:

  :route     what `gowl-menu-activate' takes to choose this row
  :label     what the row says
  :icon      a glyph, or nil
  :icon-name a themed icon name, for a row that has a real icon --- an
             application's, from its desktop entry.  Not pixels: turning
             one into an image needs an icon theme, which is what the
             on-screen card does and a completing-read cannot
  :detail    a second line: a description, or the path when searching
  :value     a right-hand reading, such as a keybinding
  :submenu   non-nil when choosing it opens another list
  :runnable  non-nil when choosing it runs something
  :checked   non-nil when it is the current choice
  :disabled  non-nil when it is listed but cannot be chosen

Guards are already evaluated and providers already run, so this is what
would be on screen right now.  */)
  (Lisp_Object route, Lisp_Object search)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlCompositor *comp = cmacs_gowl_compositor;
  GPtrArray      *rows;
  Lisp_Object     result = Qnil;
  guint           i;

  if (!NILP (route))
    CHECK_STRING (route);
  if (!NILP (search))
    {
      CHECK_STRING (search);
      rows = gowl_menu_search (gowl_menu_get_default (), comp,
                               SSDATA (search));
    }
  else
    {
      rows = gowl_menu_list (gowl_menu_get_default (), comp,
                             NILP (route) ? NULL : SSDATA (route));
    }
  if (rows == NULL)
    return unbind_to (lock_count, Qnil);

  for (i = rows->len; i > 0; i--)
    {
      const GowlMenuRow *row = g_ptr_array_index (rows, i - 1);
      Lisp_Object plist = Qnil;

      plist = Fcons (row->disabled ? Qt : Qnil, plist);
      plist = Fcons (intern_c_string (":disabled"), plist);
      plist = Fcons (row->checked ? Qt : Qnil, plist);
      plist = Fcons (intern_c_string (":checked"), plist);
      plist = Fcons (row->runnable ? Qt : Qnil, plist);
      plist = Fcons (intern_c_string (":runnable"), plist);
      plist = Fcons (row->submenu ? Qt : Qnil, plist);
      plist = Fcons (intern_c_string (":submenu"), plist);
      plist = Fcons (row->value != NULL ? build_string (row->value) : Qnil,
                     plist);
      plist = Fcons (intern_c_string (":value"), plist);
      plist = Fcons (row->detail != NULL ? build_string (row->detail) : Qnil,
                     plist);
      plist = Fcons (intern_c_string (":detail"), plist);
      plist = Fcons (row->icon_name != NULL ? build_string (row->icon_name)
                                            : Qnil, plist);
      plist = Fcons (intern_c_string (":icon-name"), plist);
      plist = Fcons (row->icon != NULL ? build_string (row->icon) : Qnil,
                     plist);
      plist = Fcons (intern_c_string (":icon"), plist);
      plist = Fcons (row->label != NULL ? build_string (row->label) : Qnil,
                     plist);
      plist = Fcons (intern_c_string (":label"), plist);
      plist = Fcons (row->route != NULL ? build_string (row->route) : Qnil,
                     plist);
      plist = Fcons (intern_c_string (":route"), plist);

      result = Fcons (plist, result);
    }
  g_ptr_array_unref (rows);
  return unbind_to (lock_count, result);
}

DEFUN ("gowl-menu-activate", Fgowl_menu_activate, Sgowl_menu_activate, 1, 1, 0,
       doc: /* Choose the menu row ROUTE names.

Returns what happened:

  a string   a submenu was opened; the string is the route to list next
  `ran'      something ran and a menu should close
  `stay'     something ran and a menu should stay up, which is what a
             volume row wants
  nil        the route named nothing that could be acted on

The action runs through the compositor's keybind dispatcher, so a menu
row does exactly what a key bound the same way would.  */)
  (Lisp_Object route)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlCompositor *comp = cmacs_gowl_compositor;
  gchar          *next = NULL;
  GowlMenuResult  result;
  Lisp_Object     answer = Qnil;

  CHECK_STRING (route);
  result = gowl_menu_activate (gowl_menu_get_default (), comp,
                               SSDATA (route), &next);
  switch (result)
    {
    case GOWL_MENU_RESULT_OPEN:
      answer = build_string (next != NULL ? next : "root");
      break;
    case GOWL_MENU_RESULT_RAN:
      answer = intern_c_string ("ran");
      break;
    case GOWL_MENU_RESULT_RAN_OPEN:
      answer = intern_c_string ("stay");
      break;
    case GOWL_MENU_RESULT_NONE:
    default:
      answer = Qnil;
      break;
    }
  g_free (next);
  return unbind_to (lock_count, answer);
}

DEFUN ("gowl-menu-parent", Fgowl_menu_parent, Sgowl_menu_parent, 1, 1, 0,
       doc: /* Return the route one level above ROUTE, or nil at the top.  */)
  (Lisp_Object route)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  gchar      *up;
  Lisp_Object result;

  CHECK_STRING (route);
  up = gowl_menu_get_parent (gowl_menu_get_default (), SSDATA (route));
  result = up != NULL ? build_string (up) : Qnil;
  g_free (up);
  return unbind_to (count, result);
}

DEFUN ("gowl-crt-p", Fgowl_crt_p, Sgowl_crt_p, 0, 0, 0,
       doc: /* Return non-nil while the whole screen is on a cathode ray tube.

See `gowl-set-crt'.  */)
  (void)
{
  specpdl_ref count;
  bool on;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;
  count = cmacs_gowl_lock_scoped ();
  on = gowl_compositor_get_crt (cmacs_gowl_compositor);
  return unbind_to (count, on ? Qt : Qnil);
}

DEFUN ("gowl-set-crt", Fgowl_set_crt, Sgowl_set_crt, 1, 1, 0,
       doc: /* Put the whole screen through a cathode ray tube, or take it off.

ON nil is off and the symbol `toggle' is the other one; anything else is
on.  The argument is required rather than optional on purpose: Emacs
hands a missing optional argument in as nil, so a bare call could only
ever mean "off" and a key bound to it would not be a toggle.

Unlike every other effect here this is not a backdrop: it captures the
finished screen and draws the whole of it back through curved glass,
scan lines, phosphor triads and halation.  It needs the `crt' module,
which CMacs loads by default, and it costs one more render of the whole
scene per frame on every output while it is on.

THE POINTER IS NOT CURVED WITH THE REST.  It sits on a hardware plane
rather than in the scene, so the shader never sees it and it stays where
it really is while everything under it has moved -- about a dozen pixels
at 1080p at the default curvature, worst two thirds of the way out.  Set
`cmacs-gowl-crt-preset' to `flat', or the curvature to 0, to keep the
phosphor without the parallax.

Returns t when the tube is on afterwards.  */)
  (Lisp_Object on)
{
  specpdl_ref count;
  bool want;

  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  if (NILP (on))
    want = false;
  else if (SYMBOLP (on) && !strcmp (SSDATA (SYMBOL_NAME (on)), "toggle"))
    want = !gowl_compositor_get_crt (cmacs_gowl_compositor);
  else
    want = true;
  gowl_compositor_set_crt (cmacs_gowl_compositor, want);
  return unbind_to (count, want ? Qt : Qnil);
}

DEFUN ("gowl-set-crt-preset", Fgowl_set_crt_preset, Sgowl_set_crt_preset,
       1, 1, 0,
       doc: /* Choose which tube `gowl-set-crt' draws.

PRESET is one of the symbols `flat', `trinitron', `consumer',
`broadcast' or `arcade'.  They differ in more than one setting each,
because the machines did: a Trinitron is a cylinder with an aperture
grille and no vertical curvature, a studio monitor has a tighter spot
and a nearly flat face, and an arcade tube is run hot enough that the
whites bloom into the scan lines.

Returns the preset now in force.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_crt_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown CRT preset: %s "
             "(want flat, trinitron, consumer, broadcast or arcade)",
             name);
    }
  gowl_config_set_crt_preset (config, name);
  return unbind_to (count, intern (gowl_config_get_crt_preset (config)));
}

DEFUN ("gowl-set-crt-look", Fgowl_set_crt_look, Sgowl_set_crt_look, 1, 3, 0,
       doc: /* Override three of the tube's settings on top of its preset.

CURVATURE is 1/R of the faceplate with R in half screen widths: 0 is a
flat panel and 0.9 is as curved as a tube can be.  SCANLINE, if given, is
how deep the dark glass between scan lines cuts, 0 to 1.  MASK, if
given, is the phosphor triad depth, 0 to 1.

Neither the scan lines nor the mask costs any brightness at any setting:
the beam is normalised to mean one over its own spacing and the mask is
a raised cosine per channel, so both change the TEXTURE of the screen
and not how bright it is.

Everything else comes from `gowl-set-crt-preset'.  Returns the curvature
now in force.  */)
  (Lisp_Object curvature, Lisp_Object scanline, Lisp_Object mask)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (curvature);
  if (!NILP (scanline))
    CHECK_NUMBER (scanline);
  if (!NILP (mask))
    CHECK_NUMBER (mask);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_crt_curvature (config, XFLOATINT (curvature));
  if (!NILP (scanline))
    gowl_config_set_crt_scanline (config, XFLOATINT (scanline));
  if (!NILP (mask))
    gowl_config_set_crt_mask (config, XFLOATINT (mask));
  return unbind_to (count,
                    make_float (gowl_config_get_crt_curvature (config)));
}

DEFUN ("gowl-leaves-preset", Fgowl_leaves_preset, Sgowl_leaves_preset, 0, 0, 0,
       doc: /* Return how far into autumn the `leaves' backdrop is.

One of the symbols `turning', `autumn', `peak', `blustery' or `gale'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  name = gowl_config_get_leaves_preset (config);
  return unbind_to (count, name != NULL ? intern (name) : Qnil);
}

DEFUN ("gowl-set-leaves-preset", Fgowl_set_leaves_preset,
       Sgowl_set_leaves_preset, 1, 1, 0,
       doc: /* Set how far into autumn the `leaves' backdrop is.

PRESET is `turning', `autumn', `peak', `blustery' or `gale'.  Each is a
whole tuned set rather than a single knob: it carries a season and a
wind at once, so `gale' is not merely `peak' with more of them, it is
the same tree in March where nothing stays on the glass.

Takes effect on the next frame it draws; it does not need a reload, and
it does not switch the backdrop on.  See `gowl-set-backdrop'.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_leaves_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown leaves preset: %s (want turning, autumn, peak, blustery or gale)", name);
    }
  gowl_config_set_leaves_preset (config, name);
  return unbind_to (count, preset);
}

DEFUN ("gowl-leaves-intensity", Fgowl_leaves_intensity, Sgowl_leaves_intensity,
       0, 0, 0,
       doc: /* Return how heavy the fall is, over and above the preset.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gdouble v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_leaves_intensity (config);
  return unbind_to (count, make_float (v));
}

DEFUN ("gowl-set-leaves-intensity", Fgowl_set_leaves_intensity,
       Sgowl_set_leaves_intensity, 1, 1, 0,
       doc: /* Set how heavy the fall is, over and above the preset.

INTENSITY is a number from 0 to 3; 1.0 is the preset as tuned.  It
scales how many leaves are falling, how many are stuck to the glass, how
fast they come down and how hard the wind blows -- and nothing else.

It deliberately leaves the LEAF SIZE alone.  Bigger leaves are not a
heavier fall, they are a closer tree -- and raising the size would do
nothing anyway, because a blade is capped against its own column so it
cannot be sliced off at the column edge.

0.0 is a bare window.  */)
  (Lisp_Object intensity)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (intensity);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_leaves_intensity (config, XFLOATINT (intensity));
  return unbind_to (count,
                    make_float (gowl_config_get_leaves_intensity (config)));
}

DEFUN ("gowl-leaves-fps", Fgowl_leaves_fps, Sgowl_leaves_fps, 0, 0, 0,
       doc: /* Return how often the leaves is redrawn, per second.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gint v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_leaves_fps (config);
  return unbind_to (count, make_fixnum (v));
}

DEFUN ("gowl-set-leaves-fps", Fgowl_set_leaves_fps, Sgowl_set_leaves_fps,
       1, 1, 0,
       doc: /* Set how often the leaves is redrawn, per second.

FPS is 0 to 144; 0 means every frame the output offers.  It is a
THROTTLE rather than a target: the pane is redrawn no more often than
this, however fast the output runs.  Lowering it is the cheapest way to
make an animated backdrop cost less.

Takes effect on the next frame; it does not need a reload.  */)
  (Lisp_Object fps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (fps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_leaves_fps (config, (gint) XFIXNUM (fps));
  return unbind_to (count,
                    make_fixnum (gowl_config_get_leaves_fps (config)));
}

DEFUN ("gowl-snow-preset", Fgowl_snow_preset, Sgowl_snow_preset, 0, 0, 0,
       doc: /* Return how hard the `snow' backdrop is falling.

One of the symbols `flurry', `light', `steady', `heavy' or `blizzard'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  name = gowl_config_get_snow_preset (config);
  return unbind_to (count, name != NULL ? intern (name) : Qnil);
}

DEFUN ("gowl-set-snow-preset", Fgowl_set_snow_preset,
       Sgowl_set_snow_preset, 1, 1, 0,
       doc: /* Set how hard the `snow' backdrop is falling.

PRESET is `flurry', `light', `steady', `heavy' or `blizzard'.  Each is a
whole tuned set rather than a single knob, and it carries TWO scales at
once: left to right it snows harder, and left to right the pane gets
colder.  A flurry is a warm window that turns what lands on it into
water within seconds; a blizzard keeps its crystals and grows frost in
from the edges.

Takes effect on the next frame it draws; it does not need a reload, and
it does not switch the backdrop on.  See `gowl-set-backdrop'.  */)
  (Lisp_Object preset)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (preset);
  name = SSDATA (SYMBOL_NAME (preset));

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  if (!gowl_config_snow_preset_valid (name))
    {
      unbind_to (count, Qnil);
      error ("Unknown snow preset: %s (want flurry, light, steady, heavy or blizzard)", name);
    }
  gowl_config_set_snow_preset (config, name);
  return unbind_to (count, preset);
}

DEFUN ("gowl-snow-intensity", Fgowl_snow_intensity, Sgowl_snow_intensity,
       0, 0, 0,
       doc: /* Return how hard it is snowing, over and above the preset.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gdouble v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_snow_intensity (config);
  return unbind_to (count, make_float (v));
}

DEFUN ("gowl-set-snow-intensity", Fgowl_set_snow_intensity,
       Sgowl_set_snow_intensity, 1, 1, 0,
       doc: /* Set how hard it is snowing, over and above the preset.

INTENSITY is a number from 0 to 3; 1.0 is the preset as tuned.  It
scales how many flakes are falling, how many have settled on the glass
and how fast they come down -- and nothing else.

It deliberately leaves the FLAKE SIZE alone, and it leaves the melt and
the frost alone too: those are the pane's TEMPERATURE, and turning the
snow up should not also freeze the window.

0.0 is a clear, warm pane.  */)
  (Lisp_Object intensity)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (intensity);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_snow_intensity (config, XFLOATINT (intensity));
  return unbind_to (count,
                    make_float (gowl_config_get_snow_intensity (config)));
}

DEFUN ("gowl-snow-fps", Fgowl_snow_fps, Sgowl_snow_fps, 0, 0, 0,
       doc: /* Return how often the snow is redrawn, per second.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gint v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_snow_fps (config);
  return unbind_to (count, make_fixnum (v));
}

DEFUN ("gowl-set-snow-fps", Fgowl_set_snow_fps, Sgowl_set_snow_fps,
       1, 1, 0,
       doc: /* Set how often the snow is redrawn, per second.

FPS is 0 to 144; 0 means every frame the output offers.  It is a
THROTTLE rather than a target: the pane is redrawn no more often than
this, however fast the output runs.  Lowering it is the cheapest way to
make an animated backdrop cost less.

Takes effect on the next frame; it does not need a reload.  */)
  (Lisp_Object fps)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (fps);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_snow_fps (config, (gint) XFIXNUM (fps));
  return unbind_to (count,
                    make_fixnum (gowl_config_get_snow_fps (config)));
}

DEFUN ("gowl-rain-preset", Fgowl_rain_preset, Sgowl_rain_preset, 0, 0, 0,
       doc: /* Return what kind of rain the `rain' backdrop shows.

One of the symbols `mist', `drizzle', `shower', `downpour' or `storm'.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  const char *name;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  name = gowl_config_get_rain_preset (config);
  return unbind_to (count, name != NULL ? intern (name) : Qnil);
}

DEFUN ("gowl-water-intensity", Fgowl_water_intensity, Sgowl_water_intensity,
       0, 0, 0,
       doc: /* Return how rough the water is, over and above its preset.  */)
  (void)
{
  GowlConfig *config;
  specpdl_ref count;
  gdouble v;

  if (cmacs_gowl_compositor == NULL)
    return Qnil;

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  v = gowl_config_get_water_intensity (config);
  return unbind_to (count, make_float (v));
}

DEFUN ("gowl-set-water-intensity", Fgowl_set_water_intensity,
       Sgowl_set_water_intensity, 1, 1, 0,
       doc: /* Set how rough the water is, over and above its preset.

INTENSITY is a number from 0 to 3; 1.0 is the preset as tuned.  It
scales the four things that together mean "how rough is it" -- the wave
height, the choppiness, how far the water bends what is behind it, and
the foam -- and nothing else.  Scaling the wavelength with them would
not make a rougher sea, it would make the same sea seen from further
away.

0.0 is a flat surface, which passes light straight through: still water
rather than a fixed distortion.  */)
  (Lisp_Object intensity)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (intensity);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    {
      unbind_to (count, Qnil);
      error ("No gowl config");
    }
  gowl_config_set_water_intensity (config, XFLOATINT (intensity));
  return unbind_to (count,
                    make_float (gowl_config_get_water_intensity (config)));
}

DEFUN ("gowl-locked-p", Fgowl_locked_p, Sgowl_locked_p, 0, 0, 0,
       doc: /* Return non-nil if the session is locked. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, gowl_compositor_is_locked (cmacs_gowl_compositor) ? Qt : Qnil);
}

DEFUN ("gowl-run-command", Fgowl_run_command, Sgowl_run_command,
       1, 1, 0,
       doc: /* Run compositor command LINE and return the reply, or nil.

LINE is a command word optionally followed by arguments, e.g. "expo",
"switcher-next" or "switcher-select 3".  Loaded gowl modules are offered
the command first, and the event is announced on the IPC socket either
way.

This is how Elisp reaches a plugin.  A gowl module is a shared object the
compositor dlopens; it exports a NAME rather than a function pointer, so
"expo" opens the overview without cmacs or gowl's core knowing that an
overview exists.  The same string works from a keybind
(`{ action: ipc_command, arg: "expo" }') and from the IPC socket. */)
  (Lisp_Object line)
{
  gchar *reply;
  Lisp_Object result = Qnil;

  GOWL_CHECK_RUNNING ();
  CHECK_STRING (line);

  cmacs_gowl_lock ();
  reply = gowl_compositor_run_command (cmacs_gowl_compositor, SSDATA (line));
  cmacs_gowl_unlock ();

  if (reply != NULL)
    {
      result = build_string (reply);
      g_free (reply);
    }
  return result;
}

DEFUN ("gowl-reload-config", Fgowl_reload_config, Sgowl_reload_config,
       0, 1, 0,
       doc: /* Reload gowl config from PATH, a YAML file.
If PATH is nil, reset the config to built-in defaults without
loading any file.  This never searches the user's config directory;
all configuration when embedded is explicit.  To read your gowl.yaml
again, use the command `cmacs-gowl-reload-config'.

Binds and window rules added from Lisp are kept, on top of the file's,
and `gowl-config-reloaded-hook' runs, which is where `cmacs-gowl-mode'
applies its options again.

The reset replaces the config object, so a `gowl-config-object'
taken before it still names the old one; take it again after.  */)
  (Lisp_Object path)
{
  GowlConfig *config;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  if (NILP (path))
    {
      /* Reset to fresh defaults: a new config in place of the old one,
         which goes (cmacs_gowl_replace_config).  That locks too; the
         mutex is recursive.  */
      cmacs_gowl_replace_config (cmacs_gowl_compositor, gowl_config_new ());
    }
  else
    {
      g_autoptr (GError) err = NULL;
      CHECK_STRING (path);
      config = gowl_compositor_get_config (cmacs_gowl_compositor);
      if (config == NULL)
        error ("No gowl config");
      if (!gowl_config_load_yaml (config, SSDATA (path), &err))
        {
          /* The message has to be copied out before the signal: a
             longjmp runs no g_autoptr cleanup, so signalling straight
             from the argument list would leak the GError.  */
          Lisp_Object msg = build_string (err->message);
          g_clear_error (&err);
          xsignal1 (Qgowl_error, msg);
        }
    }

  return cmacs_gowl_unbind_to_and_run_reloaded (count, Qt);
}

DEFUN ("gowl-reload-config-from-search-path",
       Fgowl_reload_config_from_search_path,
       Sgowl_reload_config_from_search_path, 0, 0, 0,
       doc: /* Reload gowl's config from its search path, in place.
Reads the first gowl.yaml the search path gives (the user's config
directory, then the system ones), loads it into the running config
object and applies it to the outputs, the keyboards and the idle timers.
Return t, or nil when the file was not read because
`evaluate-gowl-config-with-cmacs' is off, in the running config or in the
file itself (see `cmacs-gowl-config-evaluation').  A file that does not
parse signals `gowl-error' and changes nothing.

Binds and window rules added from Lisp stay, on top of the file's; the
ones an earlier read of the file brought are replaced.  Then
`gowl-config-reloaded-hook' runs.

Unlike `gowl-reload-config', this does search the user's config
directory: it is what the command `cmacs-gowl-reload-config' and the
`gowl_reload_config' tool do.  The config object is loaded into, not
replaced, so a `gowl-config-object' taken earlier stays valid.  */)
  (void)
{
  GError *err = NULL;
  gboolean read;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  if (!cmacs_gowl_reload_from_search_path (&read, &err))
    {
      /* Copied out before the signal: a longjmp runs no cleanup.  */
      Lisp_Object msg = build_string (err != NULL ? err->message
                                      : "gowl.yaml could not be read");
      g_clear_error (&err);
      xsignal1 (Qgowl_error, msg);
    }

  /* Also when the file was kept out: Lisp's settings are asked for
     again, and that is all a reload is then.  */
  return cmacs_gowl_unbind_to_and_run_reloaded (count, read ? Qt : Qnil);
}


/* ── Input recording ─────────────────────────────────────────────────
 *
 * The elisp face of GowlInputRecorder.  Present here, and not only over
 * MCP, for one reason above the others: somebody who did not start a
 * recording needs a way to end it.  `gowl-stop-recording' with no
 * argument does that without the token, which is the same guarantee
 * Super+Shift+Escape gives from the keyboard.
 *
 * Consent lives in gowl's own `input-recording' config key and is off
 * by default.  It is deliberately not the switch that allows
 * `send_keys' or any other injection path: capturing what somebody
 * types is a different permission from typing for them.  See
 * deps/gowl/docs/input-recording.org for what the compositor can and
 * cannot recognise as a secret -- in short, the lock screen and an
 * app-id/title deny list, and *not* a password field inside an
 * ordinary window.
 */

/* Signal `gowl-error' with ERR's message, consuming it.  A longjmp
   runs no g_auto cleanup, so a GError still live when `xsignal' runs
   is leaked; this is the one place the copy-then-free-then-signal
   order is written.  Used by the recording and staging DEFUNs.  */
static AVOID
cmacs_gowl_signal_gerror (GError *err)
{
  Lisp_Object msg = build_string (err != NULL ? err->message
                                              : "gowl: failed");
  if (err != NULL)
    g_error_free (err);
  xsignal1 (Qgowl_error, msg);
}

/* The compositor's recorder, or signal if gowl is not running.  A
 * missing recorder and a recorder that refuses must not read the
 * same. */

static GowlInputRecorder *
cmacs_gowl_recorder (void)
{
  GowlInputRecorder *rec;

  GOWL_CHECK_RUNNING ();

  rec = gowl_compositor_get_input_recorder (cmacs_gowl_compositor);
  if (rec == NULL)
    error ("Gowl has no input recorder");

  return rec;
}

DEFUN ("gowl-start-recording", Fgowl_start_recording,
       Sgowl_start_recording, 0, 2, 0,
       doc: /* Start recording real key and pointer input.
Return a JSON string carrying the recording's token, its limits and its
counters.  MAX-SECONDS defaults to 120 (maximum 3600) and MAX-EVENTS to
4096 (maximum 100000); the ring drops its oldest entries when full and
reports how many.

Signals `gowl-error' unless gowl's `input-recording' config key is
set -- that key is the consent gate, it is off by default, and it is
separate from anything allowing input injection.

While the recording runs the screen is framed in red.  It stops itself
after MAX-SECONDS, and `gowl-stop-recording' with no argument, or
Super+Shift+Escape, stops it at any time. */)
  (Lisp_Object max_seconds, Lisp_Object max_events)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlInputRecorder *rec;
  GError *err = NULL;
  gchar *token;
  gchar *status;
  Lisp_Object result;
  guint secs, events;

  rec = cmacs_gowl_recorder ();

  secs = 0;
  events = 0;
  if (!NILP (max_seconds))
    {
      CHECK_FIXNUM (max_seconds);
      if (XFIXNUM (max_seconds) > 0)
        secs = (guint) XFIXNUM (max_seconds);
    }
  if (!NILP (max_events))
    {
      CHECK_FIXNUM (max_events);
      if (XFIXNUM (max_events) > 0)
        events = (guint) XFIXNUM (max_events);
    }

  /* No g_auto* in these recording DEFUNs: every one of them signals,
     and a longjmp runs no cleanup, so each GError and string is freed
     by hand before the signal or the return.  */
  token = gowl_input_recorder_start (rec, secs, events, &err);
  if (token == NULL)
    cmacs_gowl_signal_gerror (err);
  g_free (token);

  status = gowl_input_recorder_status (rec);
  result = build_string (status ? : "{}");
  g_free (status);
  return unbind_to (count, result);
}

DEFUN ("gowl-drain-recording", Fgowl_drain_recording,
       Sgowl_drain_recording, 1, 1, 0,
       doc: /* Take everything recorded since the last drain, as JSON.
TOKEN is the token `gowl-start-recording' returned.  The recording keeps
running.  The reply carries `dropped' (since the last drain) and
`dropped_total', so a demonstration that overflowed the ring is reported
rather than passed off as complete, plus `active' and `stop_reason'. */)
  (Lisp_Object token)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlInputRecorder *rec;
  GError *err = NULL;
  gchar *json;
  Lisp_Object result;

  CHECK_STRING (token);
  rec = cmacs_gowl_recorder ();

  json = gowl_input_recorder_drain (rec, SSDATA (token), &err);
  if (json == NULL)
    cmacs_gowl_signal_gerror (err);

  result = build_string (json);
  g_free (json);
  return unbind_to (count, result);
}

DEFUN ("gowl-stop-recording", Fgowl_stop_recording,
       Sgowl_stop_recording, 0, 1, "",
       doc: /* Stop the running input recording.
With TOKEN, stop that recording and return its remaining events as
JSON, the same shape `gowl-drain-recording' returns.

With no TOKEN, stop whatever is running and return t -- this is the way
out for somebody who did not start the recording and has no handle on
it.  Buffered events are kept, so whoever did start it can still drain
them; the stop ends the capture, not the read. */)
  (Lisp_Object token)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlInputRecorder *rec;
  GError *err = NULL;
  gchar *json;
  Lisp_Object result;

  rec = cmacs_gowl_recorder ();

  if (NILP (token))
    {
      gowl_input_recorder_force_stop (rec, "stopped from cmacs");
      return unbind_to (count, Qt);
    }

  CHECK_STRING (token);
  json = gowl_input_recorder_stop (rec, SSDATA (token), &err);
  if (json == NULL)
    cmacs_gowl_signal_gerror (err);

  result = build_string (json);
  g_free (json);
  return unbind_to (count, result);
}

DEFUN ("gowl-recording-status", Fgowl_recording_status,
       Sgowl_recording_status, 0, 0, 0,
       doc: /* Return the input recorder's state as a JSON string.
Consumes nothing.  Carries whether a recording is active, its token,
its limits, how many events were dropped or withheld and why, and a
standing note about what the compositor's secret suppression can and
cannot see. */)
  (void)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlInputRecorder *rec;
  gchar *json;
  Lisp_Object result;

  rec = cmacs_gowl_recorder ();
  json = gowl_input_recorder_status (rec);
  result = build_string (json ? : "{}");
  g_free (json);

  return unbind_to (count, result);
}

DEFUN ("gowl-recording-active-p", Fgowl_recording_active_p,
       Sgowl_recording_active_p, 0, 0, 0,
       doc: /* Return t if an input recording is running, else nil. */)
  (void)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlInputRecorder *rec;

  rec = cmacs_gowl_recorder ();
  return unbind_to (count, gowl_input_recorder_is_active (rec) ? Qt : Qnil);
}

DEFUN ("gowl-config-get", Fgowl_config_get, Sgowl_config_get, 1, 1, 0,
       doc: /* Get a config property by name.
Supported: border-width, terminal, menu, mfact, nmaster, tag-count,
           repeat-rate, repeat-delay, sloppyfocus, log-level, tray.

`tray' is whether this session's system-tray register is turned ON,
which is not `gowl-tray-serving-p' --- that says whether the bus has
already handed over `org.kde.StatusNotifierWatcher', and the request
for it is answered on a thread some time after the compositor starts.
Anything deciding whether gowl is the tray for this session wants this
one; anything reporting what is true right now wants the other.  */)
  (Lisp_Object property)
{
  GowlConfig *config;
  const gchar *prop;
  specpdl_ref count;

  CHECK_STRING (property);
  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);

  prop = SSDATA (property);

  if (g_strcmp0 (prop, "border-width") == 0)
    return unbind_to (count,
                      make_fixnum (gowl_config_get_border_width (config)));
  if (g_strcmp0 (prop, "terminal") == 0)
    return unbind_to (count,
                      build_string (gowl_config_get_terminal (config) ? : ""));
  if (g_strcmp0 (prop, "menu") == 0)
    return unbind_to (count,
                      build_string (gowl_config_get_menu (config) ? : ""));
  if (g_strcmp0 (prop, "mfact") == 0)
    return unbind_to (count, make_float (gowl_config_get_mfact (config)));
  if (g_strcmp0 (prop, "nmaster") == 0)
    return unbind_to (count,
                      make_fixnum (gowl_config_get_nmaster (config)));
  if (g_strcmp0 (prop, "tag-count") == 0)
    return unbind_to (count,
                      make_fixnum (gowl_config_get_tag_count (config)));
  if (g_strcmp0 (prop, "repeat-rate") == 0)
    return unbind_to (count,
                      make_fixnum (gowl_config_get_repeat_rate (config)));
  if (g_strcmp0 (prop, "repeat-delay") == 0)
    return unbind_to (count,
                      make_fixnum (gowl_config_get_repeat_delay (config)));
  if (g_strcmp0 (prop, "sloppyfocus") == 0)
    return unbind_to (count,
                      gowl_config_get_sloppyfocus (config) ? Qt : Qnil);
  if (g_strcmp0 (prop, "tray") == 0)
    return unbind_to (count, gowl_config_get_tray (config) ? Qt : Qnil);
  if (g_strcmp0 (prop, "force-seat-keyboard") == 0)
    return unbind_to (count,
                      gowl_config_get_force_seat_keyboard (config)
                      ? Qt : Qnil);
  if (g_strcmp0 (prop, "log-level") == 0)
    return unbind_to (count,
                      build_string (gowl_config_get_log_level (config) ? : ""));
  if (g_strcmp0 (prop, "border-color-focus") == 0)
    return unbind_to (count, build_string (
      gowl_config_get_border_color_focus (config) ? : ""));
  if (g_strcmp0 (prop, "border-color-unfocus") == 0)
    return unbind_to (count, build_string (
      gowl_config_get_border_color_unfocus (config) ? : ""));
  if (g_strcmp0 (prop, "border-color-urgent") == 0)
    return unbind_to (count, build_string (
      gowl_config_get_border_color_urgent (config) ? : ""));
  if (g_strcmp0 (prop, "evaluate-gowl-config-with-cmacs") == 0)
    return unbind_to (count,
                      gowl_config_get_evaluate_gowl_config_with_cmacs (config)
                      ? Qt : Qnil);
  if (g_strcmp0 (prop, "evaluate-c-config-with-cmacs") == 0)
    return unbind_to (count,
                      gowl_config_get_evaluate_c_config_with_cmacs (config)
                      ? Qt : Qnil);

  error ("Unknown config property: %s", prop);
}

DEFUN ("gowl-config-generate-yaml", Fgowl_config_generate_yaml,
       Sgowl_config_generate_yaml, 0, 0, 0,
       doc: /* Generate YAML from the current runtime config.
Returns the YAML as a string.  Useful for saving config changes. */)
  (void)
{
  GowlConfig *config;
  gchar *yaml;
  Lisp_Object result;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);

  yaml = gowl_config_generate_yaml (config);
  result = build_string (yaml ? yaml : "");
  g_free (yaml);
  return unbind_to (count, result);
}


/* ══════════════════════════════════════════════════════════════════════
 * MODULE SYSTEM
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-load-module", Fgowl_load_module, Sgowl_load_module,
       1, 1, 0,
       doc: /* Load a gowl module.
PATH is either an absolute path to a .so file, or a bare module
name (e.g. "recording") — in which case the standard search paths
are used to locate the .so, same as `gowl-enable-module'. */)
  (Lisp_Object path)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GError *err = NULL;
  g_autofree gchar *resolved = NULL;
  const gchar *input;

  CHECK_STRING (path);
  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  input = SSDATA (path);

  /* If the argument is a bare name (no slash and no .so suffix),
     resolve via the standard search paths. */
  if (strchr (input, '/') == NULL && !g_str_has_suffix (input, ".so"))
    {
      resolved = cmacs_gowl_find_module (input);
      if (resolved == NULL)
        xsignal1 (Qgowl_error,
                  concat3 (build_string ("Module not found: "),
                           path, empty_unibyte_string));
      input = resolved;
    }

  if (!gowl_module_manager_load_module (mgr, input, &err))
    {
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      xsignal1 (Qgowl_error, msg);
    }

  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-list-modules", Fgowl_list_modules, Sgowl_list_modules,
       0, 0, 0,
       doc: /* Return a list of module info alists.
Each element is ((name . NAME) (description . DESC) (version . VER)). */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GList *modules, *l;
  Lisp_Object result = Qnil;

  GOWL_CHECK_RUNNING ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return unbind_to (lock_count, Qnil);

  modules = gowl_module_manager_get_modules (mgr);
  for (l = modules; l != NULL; l = l->next)
    {
      GowlModuleInfo *info = (GowlModuleInfo *) l->data;
      const gchar *n = gowl_module_info_get_name (info);
      const gchar *d = gowl_module_info_get_description (info);
      const gchar *v = gowl_module_info_get_version (info);
      Lisp_Object entry = list3 (
        Fcons (intern ("name"), build_string (n ? n : "")),
        Fcons (intern ("description"), build_string (d ? d : "")),
        Fcons (intern ("version"), build_string (v ? v : "")));
      result = Fcons (entry, result);
    }
  g_list_free_full (modules, (GDestroyNotify) gowl_module_info_free);

  return unbind_to (lock_count, Fnreverse (result));
}

DEFUN ("gowl-load-modules-from-dir", Fgowl_load_modules_from_dir,
       Sgowl_load_modules_from_dir, 1, 1, 0,
       doc: /* Load all gowl modules (.so files) from DIRECTORY. */)
  (Lisp_Object dir)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;

  CHECK_STRING (dir);
  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  gowl_module_manager_load_from_directory (mgr, SSDATA (dir));
  return unbind_to (lock_count, Qt);
}

/* Helper: find a loaded module by name. */
static GowlModule *
cmacs_gowl_find_loaded_module (const gchar *name)
{
  GowlModuleManager *mgr;

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return NULL;

  return gowl_module_manager_find_module (mgr, name);
}

DEFUN ("gowl-enable-module", Fgowl_enable_module, Sgowl_enable_module,
       1, 1, 0,
       doc: /* Enable a gowl module by NAME (a string).
Finds the module .so, loads it, activates it, and dispatches startup.
Returns t on success.  Signals `gowl-error' if the module cannot be
found or fails to load. */)
  (Lisp_Object name)
{
  specpdl_ref lock_count;
  GowlModuleManager *mgr;
  GowlModule *mod;
  gchar *so_path = NULL;
  GError *err = NULL;

  CHECK_STRING (name);
  GOWL_CHECK_RUNNING ();

  /* Scene-effect activation and startup mutate the scene. Serialize
     them with the compositor frame loop, including reactivation --
     and from the first question to the compositor, the module
     manager.  */
  lock_count = cmacs_gowl_lock_scoped ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  mod = cmacs_gowl_find_loaded_module (SSDATA (name));
  if (mod == NULL)
    {
      so_path = cmacs_gowl_find_module (SSDATA (name));
      if (so_path == NULL)
        g_set_error (&err, G_FILE_ERROR, G_FILE_ERROR_NOENT,
                     "Module not found: %s", SSDATA (name));
      else if (gowl_module_manager_load_module (mgr, so_path, &err))
        {
          mod = cmacs_gowl_find_loaded_module (SSDATA (name));
          if (mod == NULL)
            g_set_error (&err, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                         "Module loaded but not found: %s", SSDATA (name));
        }
    }
  if (mod != NULL && !gowl_module_get_is_active (mod))
    {
      if (!gowl_module_activate (mod))
        g_set_error (&err, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                     "Module activation failed: %s", SSDATA (name));
      else if (GOWL_IS_STARTUP_HANDLER (mod))
        gowl_startup_handler_on_startup (GOWL_STARTUP_HANDLER (mod),
                                         cmacs_gowl_compositor);
    }
  gowl_layout_adopt_providers (cmacs_gowl_compositor);
  /* A recording that ends by itself reports too, not only one stopped
     by `gowl-record-stop'.  */
  if (mod != NULL && GOWL_IS_RECORDING_PROVIDER (mod))
    cmacs_gowl_recording_watch (mod);
  if (mod != NULL && GOWL_IS_LAYOUT_PROVIDER (mod))
    {
      GList *monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
      GList *item;
      for (item = monitors; item != NULL; item = item->next)
        gowl_compositor_arrange (cmacs_gowl_compositor, item->data);
    }
  g_free (so_path);
  if (err != NULL)
    {
      /* Copied out and freed before the signal: a longjmp runs no
         g_auto cleanup, so the old g_autoptr leaked the error.  The
         specpdl releases the lock.  */
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      xsignal1 (Qgowl_error, msg);
    }

  return unbind_to (lock_count, Qt);
}



DEFUN ("gowl-disable-module", Fgowl_disable_module, Sgowl_disable_module,
       1, 1, 0,
       doc: /* Disable a loaded gowl module by NAME.
Deactivates the module.  Returns t if found, nil otherwise. */)
  (Lisp_Object name)
{
  GowlModule *mod;

  CHECK_STRING (name);
  GOWL_CHECK_RUNNING ();

  cmacs_gowl_lock ();
  mod = cmacs_gowl_find_loaded_module (SSDATA (name));
  if (mod != NULL && gowl_module_get_is_active (mod))
    gowl_module_deactivate (mod);
  if (mod != NULL && GOWL_IS_LAYOUT_PROVIDER (mod))
    {
      GList *monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
      GList *item;
      for (item = monitors; item != NULL; item = item->next)
        gowl_compositor_arrange (cmacs_gowl_compositor, item->data);
    }
  cmacs_gowl_unlock ();
  return mod != NULL ? Qt : Qnil;
}

DEFUN ("gowl-configure-module", Fgowl_configure_module,
       Sgowl_configure_module, 2, 2, 0,
       doc: /* Configure module NAME with ALIST.
ALIST is an association list of (KEY . VALUE) pairs where both KEY
and VALUE are strings.  Builds the module config hash and calls
gowl_module_manager_configure_all. */)
  (Lisp_Object name, Lisp_Object alist)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GHashTable *inner, *outer;
  Lisp_Object tail, pair;

  CHECK_STRING (name);
  CHECK_LIST (alist);
  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  /* Convert alist to GHashTable<str,str>. */
  inner = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, g_free);
  for (tail = alist; CONSP (tail); tail = XCDR (tail))
    {
      pair = XCAR (tail);
      if (!CONSP (pair))
        continue;
      CHECK_STRING (XCAR (pair));
      CHECK_STRING (XCDR (pair));
      g_hash_table_insert (inner,
                           g_strdup (SSDATA (XCAR (pair))),
                           g_strdup (SSDATA (XCDR (pair))));
    }

  outer = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (outer, SSDATA (name), inner);

  /* Lock the compositor mutex — configure may trigger scene graph
     modifications (e.g. bar_redraw_all calls wlr_scene_buffer_set_buffer). */
  gowl_module_manager_configure_all (mgr, outer);

  g_hash_table_unref (outer);
  g_hash_table_unref (inner);
  return unbind_to (lock_count, Qt);
}


/* ══════════════════════════════════════════════════════════════════════
 * GABBREV: VARIABLE TYPES DEFINED IN LISP
 *
 * gowl's text expander (deps/gowl/docs/gabbrev.org) resolves a match's
 * variables through types; libgowl keeps a registry of extra ones,
 * which win over the module's built-in types.  `gowl-gabbrev-register-
 * type' puts a Lisp-backed type in it: its C function -- called on the
 * COMPOSITOR thread, which must neither block nor touch the Lisp VM --
 * writes one form naming the request by its id and hands it to Emacs's
 * main loop, exactly as a `custom' keybind does.  Lisp answers when it
 * likes, through `gowl-run-command' "gabbrev-resolve ID JSON", which
 * reaches gowl_gabbrev_request_return_by_id() and is posted back to the
 * compositor's event loop by the module.
 *
 * The request itself stays with the expansion that made it (it is
 * reference counted there); Lisp only ever holds the number.  If the
 * expansion gave up meanwhile -- its timeout, the user typing on -- the
 * late answer finds no request and is dropped.  An error escaping the
 * form fails the request here, so a broken Lisp function costs that one
 * expansion and says why, rather than leaving it to time out.
 * ══════════════════════════════════════════════════════════════════════ */

typedef struct
{
  guint64 id;
  gchar *form;
} CmacsGowlGabbrevCall;

static void
cmacs_gowl_gabbrev_call_free (gpointer data)
{
  CmacsGowlGabbrevCall *call = data;

  g_free (call->form);
  g_free (call);
}

/* Emacs's main thread: evaluate the form; an error fails the request. */
static gboolean
cmacs_gowl_gabbrev_idle (gpointer data)
{
  CmacsGowlGabbrevCall *call = data;
  GError *err = NULL;
  gchar *result;

  result = cmacs_dispatch_eval (call->form, &err);
  if (result == NULL)
    {
      gowl_gabbrev_request_return_by_id (call->id, NULL,
                                         err != NULL ? err->message
                                         : "the Lisp function failed");
      g_clear_error (&err);
    }
  g_free (result);
  return G_SOURCE_REMOVE;
}

/* A JSON object of the values resolved so far, for the Lisp side. */
static gchar *
cmacs_gowl_gabbrev_vars_json (GHashTable *vars)
{
  GString *out = g_string_new ("{");
  GHashTableIter iter;
  gpointer key, value;
  gboolean first = TRUE;

  g_hash_table_iter_init (&iter, vars);
  while (g_hash_table_iter_next (&iter, &key, &value))
    {
      g_autofree gchar *k = cmacs_dispatch_json_escape (key);
      g_autofree gchar *v = cmacs_dispatch_json_escape (value);

      g_string_append_printf (out, "%s\"%s\":\"%s\"", first ? "" : ",", k, v);
      first = FALSE;
    }
  g_string_append_c (out, '}');
  return g_string_free (out, FALSE);
}

/* The type's resolver, on the compositor thread.  DATA is the type's
   name.  Only strings cross to the main thread. */
static void
cmacs_gowl_gabbrev_resolve (GowlGabbrevRequest *request, gpointer data)
{
  const gchar *type = data;
  CmacsGowlGabbrevCall *call;
  g_autofree gchar *vars = NULL;
  g_autofree gchar *e_type = NULL, *e_name = NULL, *e_params = NULL;
  g_autofree gchar *e_vars = NULL, *e_trigger = NULL;
  g_autofree gchar *e_app = NULL, *e_title = NULL;

  vars = cmacs_gowl_gabbrev_vars_json (gowl_gabbrev_request_get_vars (request));
  e_type = cmacs_dispatch_lisp_escape (type);
  e_name = cmacs_dispatch_lisp_escape (gowl_gabbrev_request_get_var_name (request));
  e_params = cmacs_dispatch_lisp_escape (gowl_gabbrev_request_get_params_json (request));
  e_vars = cmacs_dispatch_lisp_escape (vars);
  e_trigger = cmacs_dispatch_lisp_escape (gowl_gabbrev_request_get_trigger (request));
  e_app = cmacs_dispatch_lisp_escape (gowl_gabbrev_request_get_app_id (request));
  e_title = cmacs_dispatch_lisp_escape (gowl_gabbrev_request_get_title (request));

  call = g_new0 (CmacsGowlGabbrevCall, 1);
  call->id = gowl_gabbrev_request_get_id (request);
  call->form = g_strdup_printf
    ("(cmacs-gowl-gabbrev--resolve %" G_GUINT64_FORMAT
     " \"%s\" \"%s\" \"%s\" \"%s\" \"%s\" \"%s\" \"%s\")",
     call->id, e_type, e_name, e_params, e_vars, e_trigger, e_app, e_title);
  cmacs_glib_invoke_on_main (cmacs_gowl_gabbrev_idle, call,
                             cmacs_gowl_gabbrev_call_free);
}

DEFUN ("gowl-gabbrev-register-type", Fgowl_gabbrev_register_type,
       Sgowl_gabbrev_register_type, 1, 1, 0,
       doc: /* Make TYPE a gabbrev variable type answered by Lisp.
TYPE is a string, the `type:' a match's variable names.  A registered
type wins over the gabbrev module's built-in type of the same name, so
registering "choice" or "form" puts their pickers in Emacs.  Each
variable of the type calls `cmacs-gowl-gabbrev--resolve' on Emacs's
main thread with the request's id, which answers it through
`gowl-run-command' "gabbrev-resolve".  Works before the compositor or
the module is running: the registry is libgowl's, process-wide.  See
`cmacs-gowl-gabbrev-define-type' for the Lisp side.  */)
  (Lisp_Object type)
{
  CHECK_STRING (type);
  if (SCHARS (type) == 0)
    error ("An empty gabbrev type name");
  gowl_gabbrev_register_var_type (SSDATA (type), cmacs_gowl_gabbrev_resolve,
                                  g_strdup (SSDATA (type)), g_free);
  return Qt;
}

DEFUN ("gowl-gabbrev-unregister-type", Fgowl_gabbrev_unregister_type,
       Sgowl_gabbrev_unregister_type, 1, 1, 0,
       doc: /* Stop answering gabbrev variable type TYPE from Lisp.
A built-in type of the same name is used again.  Returns t when TYPE
was registered.  */)
  (Lisp_Object type)
{
  CHECK_STRING (type);
  return gowl_gabbrev_unregister_var_type (SSDATA (type)) ? Qt : Qnil;
}

/* ══════════════════════════════════════════════════════════════════════
 * WALLPAPER
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-set-wallpaper", Fgowl_set_wallpaper, Sgowl_set_wallpaper,
       1, 2, 0,
       doc: /* Set the desktop wallpaper to IMAGE-PATH.
Optional MODE is a scaling mode string: "fill" (default), "fit",
"center", "stretch", or "tile".
Configures the wallpaper module and applies to all current monitors. */)
  (Lisp_Object image_path, Lisp_Object mode)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GHashTable *outer, *inner;
  GList *monitors, *l;
  const gchar *mode_str;

  CHECK_STRING (image_path);
  if (!NILP (mode))
    CHECK_STRING (mode);
  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  mode_str = NILP (mode) ? "fill" : SSDATA (mode);

  /* Build the module_configs hash:
     { "wallpaper" => { "path" => PATH, "mode" => MODE } } */
  inner = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (inner, (gpointer) "path", SSDATA (image_path));
  g_hash_table_insert (inner, (gpointer) "mode", (gpointer) mode_str);

  outer = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (outer, (gpointer) "wallpaper", inner);
  gowl_module_manager_configure_all (mgr, outer);
  /* Re-dispatch wallpaper on every monitor to apply immediately. */
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    gowl_module_manager_dispatch_wallpaper_output (mgr,
                                                   cmacs_gowl_compositor,
                                                   l->data);

  g_hash_table_unref (outer);
  g_hash_table_unref (inner);

  /* Track for gowl-wallpaper-info. */
  g_free (cmacs_wallpaper_path);
  cmacs_wallpaper_path = g_strdup (SSDATA (image_path));
  g_free (cmacs_wallpaper_mode);
  cmacs_wallpaper_mode = g_strdup (mode_str);

  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-set-output-wallpaper", Fgowl_set_output_wallpaper,
       Sgowl_set_output_wallpaper, 1, 3, 0,
       doc: /* Give the screen OUTPUT a wallpaper of its own.

OUTPUT names a display the way the monitor configuration does: a
connector name ("DP-1"), "Make Model", "Make Model Serial", or "*" for
anything unnamed.  IMAGE-PATH is the picture; optional MODE is that
screen's scaling mode ("fill", "fit", "center", "stretch", "tile"),
defaulting to the wallpaper module's.

A nil IMAGE-PATH drops the entry, so the screen falls back to the tag's
wallpaper or the plain one.

This exists because a 21:9 desk monitor and a 16:9 laptop lid cannot
honestly share one picture: "fill" centre-crops a third off the 16:9
image to cover the ultrawide, and "fit" letterboxes it the other way
round.  An output entry beats a per-tag wallpaper, because unlike the
tag, the shape of a panel does not change.

Applies immediately.  See `cmacs-gowl-wallpaper-outputs' to declare a
whole set.  */)
  (Lisp_Object output, Lisp_Object image_path, Lisp_Object mode)
{
  GowlModuleManager *mgr;
  GowlConfig *config;
  GList *monitors, *l;

  CHECK_STRING (output);
  if (!NILP (image_path))
    CHECK_STRING (image_path);
  if (!NILP (mode))
    CHECK_STRING (mode);
  GOWL_CHECK_RUNNING ();

  cmacs_gowl_lock ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config != NULL)
    {
      gowl_config_set_wallpaper_output (config, SSDATA (output),
                                        NILP (image_path)
                                        ? NULL : SSDATA (image_path),
                                        NILP (mode) ? NULL : SSDATA (mode));
      /* Every monitor, not only the named one: a key may be a wildcard
         or a make/model that more than one screen answers to, and the
         module's own check makes a screen whose picture did not change
         free. */
      mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
      if (mgr != NULL)
        {
          monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
          for (l = monitors; l != NULL; l = l->next)
            gowl_module_manager_dispatch_wallpaper_output (
              mgr, cmacs_gowl_compositor, l->data);
        }
    }
  cmacs_gowl_unlock ();

  if (config == NULL)
    error ("No gowl config");
  return Qt;
}

DEFUN ("gowl-wallpaper-info", Fgowl_wallpaper_info, Sgowl_wallpaper_info,
       0, 0, 0,
       doc: /* Return the current wallpaper configuration as an alist.
Keys: path (image file), mode (scaling mode).
Returns nil if no wallpaper has been set. */)
  (void)
{
  if (cmacs_wallpaper_path == NULL)
    return Qnil;

  return list2 (Fcons (intern ("path"),
                       build_string (cmacs_wallpaper_path)),
                Fcons (intern ("mode"),
                       build_string (cmacs_wallpaper_mode
                                     ? cmacs_wallpaper_mode : "fill")));
}


/* ══════════════════════════════════════════════════════════════════════
 * ALPHA / OPACITY
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-set-client-alpha", Fgowl_set_client_alpha,
       Sgowl_set_client_alpha, 2, 3, 0,
       doc: /* Set the opacity of CLIENT to ALPHA (a float 0.0 to 1.0) and keep it.

The opacity is PINNED: the alpha module's focus dimming leaves CLIENT at
ALPHA whether it has focus or not, the same as a window rule's
`opacity'.  Without the pin the module rewrote the opacity on the next
focus change, so a window kept opaque by re-setting it after every focus
change flashed the dimmed value first.

ALPHA nil unpins CLIENT, leaving its current opacity until the next
focus change.  With TRANSIENT non-nil, ALPHA is applied without pinning,
and lasts only until the next focus change.  */)
  (Lisp_Object client, Lisp_Object alpha, Lisp_Object transient)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  double val;

  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);
  if (NILP (alpha))
    {
      gowl_client_set_pinned_alpha (c, 0.0f);
      return unbind_to (count, Qt);
    }
  CHECK_NUMBER (alpha);
  val = XFLOATINT (alpha);
  if (!NILP (transient) || val <= 0.0)
    gowl_client_set_alpha (c, (gfloat) val);
  else
    gowl_client_set_pinned_alpha (c, (gfloat) val);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-client-pinned-alpha", Fgowl_client_pinned_alpha,
       Sgowl_client_pinned_alpha, 1, 1, 0,
       doc: /* Return the opacity pinned on CLIENT, or nil when none is.
See `gowl-set-client-alpha'.  */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  gfloat pinned;

  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);
  pinned = gowl_client_get_pinned_alpha (c);
  return unbind_to (count, pinned > 0.0f ? make_float (pinned) : Qnil);
}

DEFUN ("gowl-set-all-alpha", Fgowl_set_all_alpha,
       Sgowl_set_all_alpha, 1, 1, 0,
       doc: /* Set opacity of ALL clients to ALPHA (a float 0.0 to 1.0).
Windows with a pinned opacity (see `gowl-set-client-alpha') are left
alone.  Returns the number of clients affected. */)
  (Lisp_Object alpha)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GList *clients, *l;
  double val;
  int count = 0;

  CHECK_NUMBER (alpha);
  GOWL_CHECK_RUNNING ();
  val = XFLOATINT (alpha);

  clients = gowl_compositor_get_clients (cmacs_gowl_compositor);
  for (l = clients; l != NULL; l = l->next)
    {
      GowlClient *c = GOWL_CLIENT (l->data);
      if (gowl_client_get_pinned_alpha (c) > 0.0f)
        continue;
      gowl_client_set_alpha (c, (gfloat) val);
      count++;
    }

  /* The text is made here, in C; the echo area waits for the lock to
     go (see cmacs_gowl_unbind_to_and_message).  */
  return cmacs_gowl_unbind_to_and_message (
    lock_count, make_fixnum (count),
    g_strdup_printf ("gowl: set alpha %.2f on %d clients", val, count));
}

DEFUN ("gowl-set-focused-alpha", Fgowl_set_focused_alpha,
       Sgowl_set_focused_alpha, 1, 1, 0,
       doc: /* Set the alpha module's focused window opacity to ALPHA.
Configures the alpha module and re-applies immediately. */)
  (Lisp_Object alpha)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GHashTable *inner, *outer;
  /* 320, not 64: "%.4f" of an unconstrained double wants up to 315
     bytes, and GCC will not narrow that through the CLAMP below (float
     range propagation gives up on the NaN case), so the buffer is sized
     for the format instead of the value.  The clamp still matters --
     it is what makes the value meaningful to the compositor. */
  char buf[320];
  gfloat a;

  CHECK_NUMBER (alpha);
  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  /* Validated and clamped before it is formatted, and that is the fix
     rather than a bigger buffer: an alpha that is not a finite number in
     0..1 is meaningless to the compositor.  It also bounds the
     formatting -- "%.4f" of an unconstrained float wants up to 315
     bytes, which is what -Wformat-truncation was pointing at. */
  a = (gfloat) XFLOATINT (alpha);
  if (!isfinite (a))
    error ("Alpha must be a finite number");
  a = CLAMP (a, 0.0f, 1.0f);
  cmacs_alpha_focused = a;
  snprintf (buf, sizeof buf, "%.4f", (gdouble) a);

  inner = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (inner, (gpointer) "focused-alpha", buf);
  outer = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (outer, (gpointer) "alpha", inner);
  gowl_module_manager_configure_all (mgr, outer);
  g_hash_table_unref (outer);
  g_hash_table_unref (inner);
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-set-unfocused-alpha", Fgowl_set_unfocused_alpha,
       Sgowl_set_unfocused_alpha, 1, 1, 0,
       doc: /* Set the alpha module's unfocused window opacity to ALPHA.
Configures the alpha module and re-applies immediately. */)
  (Lisp_Object alpha)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GHashTable *inner, *outer;
  /* 320, not 64: "%.4f" of an unconstrained double wants up to 315
     bytes, and GCC will not narrow that through the CLAMP below (float
     range propagation gives up on the NaN case), so the buffer is sized
     for the format instead of the value.  The clamp still matters --
     it is what makes the value meaningful to the compositor. */
  char buf[320];
  gfloat a;

  CHECK_NUMBER (alpha);
  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  /* Validated and clamped before it is formatted, and that is the fix
     rather than a bigger buffer: an alpha that is not a finite number in
     0..1 is meaningless to the compositor.  It also bounds the
     formatting -- "%.4f" of an unconstrained float wants up to 315
     bytes, which is what -Wformat-truncation was pointing at. */
  a = (gfloat) XFLOATINT (alpha);
  if (!isfinite (a))
    error ("Alpha must be a finite number");
  a = CLAMP (a, 0.0f, 1.0f);
  cmacs_alpha_unfocused = a;
  snprintf (buf, sizeof buf, "%.4f", (gdouble) a);

  inner = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (inner, (gpointer) "unfocused-alpha", buf);
  outer = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (outer, (gpointer) "alpha", inner);
  gowl_module_manager_configure_all (mgr, outer);
  g_hash_table_unref (outer);
  g_hash_table_unref (inner);
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-alpha-info", Fgowl_alpha_info, Sgowl_alpha_info,
       0, 0, 0,
       doc: /* Return the current alpha module configuration as an alist.
Returns ((focused-alpha . F) (unfocused-alpha . F)) or nil if
the alpha module has never been configured. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModule *mod;

  GOWL_CHECK_RUNNING ();

  mod = cmacs_gowl_find_loaded_module ("alpha");
  if (mod == NULL)
    return unbind_to (lock_count, Qnil);

  return unbind_to (lock_count, list2 (Fcons (intern ("focused-alpha"),
                       make_float (cmacs_alpha_focused)),
                Fcons (intern ("unfocused-alpha"),
                       make_float (cmacs_alpha_unfocused))));
}

/* ══════════════════════════════════════════════════════════════════════
 * GAPS (vanitygaps)
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-set-gaps", Fgowl_set_gaps, Sgowl_set_gaps, 1, 1, 0,
       doc: /* Configure the vanitygaps module with ALIST.
ALIST is an alist of string key-value pairs.  Supported keys:
"inner-gap", "outer-gap", "inner-h", "inner-v", "outer-h", "outer-v".
Re-arranges all monitors immediately. */)
  (Lisp_Object alist)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GHashTable *inner, *outer;
  GList *monitors, *l;
  Lisp_Object tail, pair;

  CHECK_LIST (alist);
  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  inner = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, g_free);
  for (tail = alist; CONSP (tail); tail = XCDR (tail))
    {
      pair = XCAR (tail);
      if (!CONSP (pair))
        continue;
      CHECK_STRING (XCAR (pair));
      CHECK_STRING (XCDR (pair));
      g_hash_table_insert (inner,
                           g_strdup (SSDATA (XCAR (pair))),
                           g_strdup (SSDATA (XCDR (pair))));
    }

  outer = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (outer, (gpointer) "vanitygaps", inner);
  gowl_module_manager_configure_all (mgr, outer);
  /* Re-arrange all monitors so gaps take effect immediately. */
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    gowl_compositor_arrange (cmacs_gowl_compositor, l->data);
  g_hash_table_unref (outer);
  g_hash_table_unref (inner);

  return unbind_to (lock_count, Qt);
}

/*
 * The palette --- one colour source for the compositor and the editor.
 *
 * The interesting direction is Emacs to gowl.  The theme in the editor
 * is the palette the user actually curates; the compositor's borders
 * and bar are the things that never got updated to match it.  So these
 * are written to be driven from `enable-theme', with the compositor
 * following the editor rather than the other way round.
 */

DEFUN ("gowl-get-palette", Fgowl_get_palette, Sgowl_get_palette, 0, 0, 0,
       doc: /* Return the compositor's colour palette as an alist.
Each element is (NAME . HEX), where NAME is a string such as "accent"
and HEX is "#rrggbb" or "#rrggbbaa".  The list is sorted by name.  */)
  (void)
{
  GowlConfig *config;
  GowlPalette *palette;
  g_auto (GStrv) names = NULL;
  Lisp_Object out = Qnil;
  gsize i, n;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();

  /* Held across the whole build.  The palette belongs to the config,
     and a reload replaces the config outright, so releasing the lock
     between reading the names and looking each colour up would leave
     `palette' pointing into freed memory.  The names are a strv of
     our own and would have survived; the palette would not.  */
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  palette = config != NULL ? gowl_config_get_palette (config) : NULL;
  if (palette != NULL)
    names = gowl_palette_names (palette);

  if (names == NULL)
    return unbind_to (count, Qnil);

  /* Built backwards so the result comes out in the sorted order the
     names already have. */
  for (n = 0; names[n] != NULL; n++)
    ;
  for (i = n; i > 0; i--)
    {
      const gchar *hex;

      hex = gowl_palette_lookup (palette, names[i - 1]);
      out = Fcons (Fcons (build_string (names[i - 1]),
			  hex != NULL ? build_string (hex) : Qnil),
		   out);
    }

  return unbind_to (count, out);
}

DEFUN ("gowl-set-palette", Fgowl_set_palette, Sgowl_set_palette, 1, 2, 0,
       doc: /* Set the compositor's colour palette and repaint.

PALETTE is either a string naming a built-in flavour --- "mocha",
"macchiato", "frappe", "latte", or "dwm" for the colours gowl used
before palettes existed --- or an alist of (NAME . HEX) entries to
override individually.  With a flavour name, optional ENTRIES is an
alist applied on top of it.

Entries set this way sit above the config file, so a later
`gowl-reload-config' does not undo them.  That is what makes following
an editor theme work: push the colours once and they stay.

Every colour the compositor draws --- borders, the bar, the lock
screen --- is redrawn.  */)
  (Lisp_Object palette, Lisp_Object entries)
{
  GowlConfig *config;
  Lisp_Object tail;
  GList *monitors, *l;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();

  if (!STRINGP (palette) && !CONSP (palette) && !NILP (palette))
    xsignal1 (Qgowl_error,
	      build_string ("PALETTE must be a flavour name or an alist"));

  /* A string in the first argument is a flavour and the alist comes
     second; an alist in the first argument is the whole request. */
  if (CONSP (palette))
    {
      entries = palette;
      palette = Qnil;
    }

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config");

  if (STRINGP (palette))
    gowl_config_set_palette_name (config, SSDATA (palette));

  for (tail = entries; CONSP (tail); tail = XCDR (tail))
    {
      Lisp_Object entry = XCAR (tail);
      Lisp_Object name, hex;

      if (!CONSP (entry))
	continue;

      name = XCAR (entry);
      hex = XCDR (entry);
      /* Accept both (NAME . HEX) and (NAME HEX): a list read out of a
	 config file is as likely a shape as a cons. */
      if (CONSP (hex))
	hex = XCAR (hex);

      if (SYMBOLP (name))
	name = SYMBOL_NAME (name);
      if (!STRINGP (name))
	continue;

      gowl_config_set_palette_color (config, SSDATA (name),
				     STRINGP (hex) ? SSDATA (hex) : NULL);
    }

  /* Borders are painted during arrange, so nothing changes on screen
     until every monitor is re-arranged. */
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    gowl_compositor_arrange (cmacs_gowl_compositor, l->data);

  return unbind_to (count, Qt);
}

DEFUN ("gowl-set-border-colors", Fgowl_set_border_colors,
       Sgowl_set_border_colors, 1, 3, 0,
       doc: /* Set the window border colours and repaint.

FOCUS, UNFOCUS and URGENT are colour specs: a literal "#rrggbb" or
"#rrggbbaa", the name of a palette entry such as "accent", or
"name/aa" for a palette entry at a different opacity.  A nil argument
leaves that border alone.

Naming a palette entry is the useful form: the border then follows
every later palette change, which is what makes a border track the
editor's theme.  A literal is frozen until it is set again.  */)
  (Lisp_Object focus, Lisp_Object unfocus, Lisp_Object urgent)
{
  GowlConfig *config;
  GList *monitors, *l;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();

  if (!NILP (focus))
    CHECK_STRING (focus);
  if (!NILP (unfocus))
    CHECK_STRING (unfocus);
  if (!NILP (urgent))
    CHECK_STRING (urgent);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config");

  if (!NILP (focus))
    g_object_set (config, "border-color-focus", SSDATA (focus), NULL);
  if (!NILP (unfocus))
    g_object_set (config, "border-color-unfocus", SSDATA (unfocus), NULL);
  if (!NILP (urgent))
    g_object_set (config, "border-color-urgent", SSDATA (urgent), NULL);

  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    gowl_compositor_arrange (cmacs_gowl_compositor, l->data);

  return unbind_to (count, Qt);
}

DEFUN ("gowl-get-border-color-specs", Fgowl_get_border_color_specs,
       Sgowl_get_border_color_specs, 0, 0, 0,
       doc: /* Return the border colour specs, unresolved.

A list (FOCUS UNFOCUS URGENT) of the strings as configured --- palette
entry names stay names.  `gowl-config-get' returns the same three
resolved to literals, which is what gets painted; this is what decides
whether they follow a palette change at all.  */)
  (void)
{
  GowlConfig *config;
  g_autofree gchar *focus = NULL;
  g_autofree gchar *unfocus = NULL;
  g_autofree gchar *urgent = NULL;

  GOWL_CHECK_RUNNING ();

  cmacs_gowl_lock ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config != NULL)
    g_object_get (config,
		  "border-color-focus", &focus,
		  "border-color-unfocus", &unfocus,
		  "border-color-urgent", &urgent,
		  NULL);
  cmacs_gowl_unlock ();

  return list3 (focus != NULL ? build_string (focus) : Qnil,
		unfocus != NULL ? build_string (unfocus) : Qnil,
		urgent != NULL ? build_string (urgent) : Qnil);
}

DEFUN ("gowl-list-palettes", Fgowl_list_palettes, Sgowl_list_palettes,
       0, 0, 0,
       doc: /* Return the names of the built-in palette flavours.  */)
  (void)
{
  const gchar * const *names;
  Lisp_Object out = Qnil;
  gsize i, n;

  names = gowl_palette_builtin_names ();
  if (names == NULL)
    return Qnil;

  for (n = 0; names[n] != NULL; n++)
    ;
  for (i = n; i > 0; i--)
    out = Fcons (build_string (names[i - 1]), out);

  return out;
}

DEFUN ("gowl-gaps-info", Fgowl_gaps_info, Sgowl_gaps_info, 0, 0, 0,
       doc: /* Return the current gap configuration as an alist.
Returns ((inner-h . N) (inner-v . N) (outer-h . N) (outer-v . N))
or nil if no gap provider is active. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GowlMonitor *mon;
  gint ih = 0, iv = 0, oh = 0, ov = 0;

  GOWL_CHECK_RUNNING ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return unbind_to (lock_count, Qnil);

  mon = gowl_get_focused_monitor ();
  if (!gowl_module_manager_get_gaps (mgr, mon, &ih, &iv, &oh, &ov))
    return unbind_to (lock_count, Qnil);

  return unbind_to (lock_count, list4 (Fcons (intern ("inner-h"), make_fixnum (ih)),
                Fcons (intern ("inner-v"), make_fixnum (iv)),
                Fcons (intern ("outer-h"), make_fixnum (oh)),
                Fcons (intern ("outer-v"), make_fixnum (ov))));
}

/* ══════════════════════════════════════════════════════════════════════
 * SCREENLOCK
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-configure-screenlock", Fgowl_configure_screenlock,
       Sgowl_configure_screenlock, 1, 1, 0,
       doc: /* Configure the screenlock module with ALIST.
ALIST is an alist of string key-value pairs.  Supported keys:
"pam-service", "auto-lock-timeout", "bg-color", "text-color",
"indicator-color", "error-color", "font", "font-size". */)
  (Lisp_Object alist)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GHashTable *inner, *outer;
  Lisp_Object tail, pair;

  CHECK_LIST (alist);
  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  inner = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, g_free);
  for (tail = alist; CONSP (tail); tail = XCDR (tail))
    {
      pair = XCAR (tail);
      if (!CONSP (pair))
        continue;
      CHECK_STRING (XCAR (pair));
      CHECK_STRING (XCDR (pair));
      g_hash_table_insert (inner,
                           g_strdup (SSDATA (XCAR (pair))),
                           g_strdup (SSDATA (XCDR (pair))));
    }

  outer = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (outer, (gpointer) "screenlock", inner);
  gowl_module_manager_configure_all (mgr, outer);
  g_hash_table_unref (outer);
  g_hash_table_unref (inner);
  return unbind_to (lock_count, Qt);
}

/* ══════════════════════════════════════════════════════════════════════
 * SCRATCHPAD
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-scratchpad-toggle", Fgowl_scratchpad_toggle,
       Sgowl_scratchpad_toggle, 1, 1, 0,
       doc: /* Show the scratchpad if it is hidden, hide it if it is shown.
The scratchpad is the panel of windows that slides up from the bottom of
the focused output: gowl's `scratchpad' module, the dropdown's twin from
the other edge.  NAME is ignored -- there is one scratchpad -- and is kept
for compatibility with named scratchpads.  Returns t if the module handled
the request, nil if it is not loaded.

`cmacs-gowl-scratchpad-toggle' is the command.  Windows join and leave
with `cmacs-gowl-scratchpad-add' and `cmacs-gowl-scratchpad-remove', and
`gowl-run-command' reaches every scratchpad command by name. */)
  (Lisp_Object name)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GowlModule        *mod;

  CHECK_STRING (name);
  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    error ("No module manager");

  mod = gowl_module_manager_find_module (mgr, "scratchpad");
  if (mod == NULL
      || !GOWL_IS_SCRATCHPAD_HANDLER (mod)
      || !gowl_module_get_is_active (mod))
    return unbind_to (lock_count, Qnil);

  /* Toggling presents windows and moves keyboard focus -- compositor
     state -- so it runs under the lock, like every call that changes it. */
  gowl_scratchpad_handler_toggle_scratchpad (
    GOWL_SCRATCHPAD_HANDLER (mod), SSDATA (name));
  return unbind_to (lock_count, Qt);
}


DEFUN ("gowl-frame-origin", Fgowl_frame_origin, Sgowl_frame_origin,
       0, 0, 0,
       doc: /* Return the Emacs frame's content origin on the monitor as (X . Y).
Finds the non-embedded tiled client (the Emacs frame) and returns
its geometry position plus border width.  Accounts for bar height
and vanitygaps. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GList *clients, *l;
  gint x, y, bw;

  GOWL_CHECK_RUNNING ();

  clients = gowl_compositor_get_clients (cmacs_gowl_compositor);
  for (l = clients; l != NULL; l = l->next)
    {
      GowlClient *c = GOWL_CLIENT (l->data);
      if (!gowl_client_get_embedded (c))
        {
          gowl_client_get_geometry (c, &x, &y, NULL, NULL);
          bw = (gint) gowl_client_get_border_width (c);
          return unbind_to (lock_count, Fcons (make_fixnum (x + bw), make_fixnum (y + bw)));
        }
    }
  return unbind_to (lock_count, Fcons (make_fixnum (0), make_fixnum (0)));
}

/* ══════════════════════════════════════════════════════════════════════
 * BAR
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-usable-area", Fgowl_usable_area, Sgowl_usable_area,
       0, 0, 0,
       doc: /* Return the focused monitor's usable window area.
Shows (x y width height) after bar and layer-shell subtraction. */)
  (void)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  gint x, y, w, h;

  GOWL_CHECK_RUNNING ();
  mon = gowl_get_focused_monitor ();
  if (mon == NULL)
    return unbind_to (count, Qnil);

  gowl_monitor_get_window_area (mon, &x, &y, &w, &h);
  return unbind_to (count, list4 (make_fixnum (x), make_fixnum (y),
                make_fixnum (w), make_fixnum (h)));
}

DEFUN ("gowl-bar-enable", Fgowl_bar_enable, Sgowl_bar_enable,
       0, 0, 0,
       doc: /* Enable the compositor status bar.
Loads the bar module, activates it, and recalculates the usable
area on all monitors so tiling accounts for the bar height. */)
  (void)
{
  GList *monitors, *l;

  GOWL_CHECK_RUNNING ();
  Fgowl_enable_module (build_string ("bar"));

  /* Recalculate usable area (subtracts bar height) and re-tile.
     Must hold mutex — arrangelayers modifies the scene graph. */
  cmacs_gowl_lock ();
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    gowl_compositor_arrangelayers (cmacs_gowl_compositor, l->data);
  cmacs_gowl_unlock ();

  return Qt;
}

DEFUN ("gowl-bar-disable", Fgowl_bar_disable, Sgowl_bar_disable,
       0, 0, 0,
       doc: /* Disable the compositor status bar.
Deactivates the bar module and reclaims the tiling space. */)
  (void)
{
  GList *monitors, *l;

  GOWL_CHECK_RUNNING ();
  Fgowl_disable_module (build_string ("bar"));

  /* Recalculate usable area (bar height now 0) and re-tile.
     Must hold mutex — arrangelayers modifies the scene graph. */
  cmacs_gowl_lock ();
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    gowl_compositor_arrangelayers (cmacs_gowl_compositor, l->data);
  cmacs_gowl_unlock ();

  return Qt;
}

DEFUN ("gowl-bar-configure", Fgowl_bar_configure,
       Sgowl_bar_configure, 1, 1, 0,
       doc: /* Configure the status bar with ALIST.
Keys: "height", "bg-color", "fg-color", "font", "font-size",
"show-tags" (true/false), and the tag-indicator colours
"tag-active-bg", "tag-active-fg", "tag-occupied-fg",
"tag-urgent-bg", "tag-urgent-fg", "tag-empty-fg".
Re-arranges monitors if height changed. */)
  (Lisp_Object alist)
{
  GList *monitors, *l;

  CHECK_LIST (alist);
  GOWL_CHECK_RUNNING ();

  Fgowl_configure_module (build_string ("bar"), alist);

  /* Recalculate usable area in case height changed.
     Must hold mutex — arrangelayers modifies the scene graph. */
  cmacs_gowl_lock ();
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    gowl_compositor_arrangelayers (cmacs_gowl_compositor, l->data);
  cmacs_gowl_unlock ();

  return Qt;
}

DEFUN ("gowl-bar-redraw", Fgowl_bar_redraw, Sgowl_bar_redraw,
       0, 0, 0,
       doc: /* Force a full redraw of all bar surfaces. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GList *monitors, *l;

  GOWL_CHECK_RUNNING ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return unbind_to (lock_count, Qnil);
  monitors = gowl_compositor_get_monitors (cmacs_gowl_compositor);
  for (l = monitors; l != NULL; l = l->next)
    gowl_module_manager_dispatch_bar_render (mgr, cmacs_gowl_compositor,
                                             l->data);
  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-bar-set-title", Fgowl_bar_set_title,
       Sgowl_bar_set_title, 1, 2, 0,
       doc: /* Set the bar's displayed title to TITLE (a string).
Overrides the default focused-client title.  Pass nil to clear
the override and revert to the focused client title.

Optional POSITION selects which bar slot receives the title:
  `top' (default) or `bottom'.

Triggers an immediate redraw. */)
  (Lisp_Object title, Lisp_Object position)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GHashTable *inner, *outer;
  GowlModuleManager *mgr;
  const char *pos_str;

  if (!NILP (title))
    CHECK_STRING (title);
  GOWL_CHECK_RUNNING ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return unbind_to (lock_count, Qnil);

  /* Resolve POSITION.  Symbols `top and `bottom are accepted;
     anything else (including nil) defaults to `top. */
  pos_str = "top";
  if (EQ (position, intern ("bottom")))
    pos_str = "bottom";

  inner = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (inner, (gpointer) "title",
                       NILP (title) ? (gpointer) "" : SSDATA (title));
  g_hash_table_insert (inner, (gpointer) "position",
                       (gpointer) pos_str);
  outer = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (outer, (gpointer) "bar", inner);

  /* Lock the compositor mutex — configure triggers bar_redraw_all
     which modifies the scene graph (wlr_scene_buffer_set_buffer). */
  gowl_module_manager_configure_all (mgr, outer);

  g_hash_table_unref (outer);
  g_hash_table_unref (inner);
  return unbind_to (lock_count, Qt);
}

/* Send one command to the bar module's IPC surface and return its reply
   as a Lisp string, or nil when the bar is not loaded.  Every bar
   DEFUN below is a thin wrapper over this.

   The mutex is held for the call because the bar's command handlers
   touch the scene graph (opening a panel, repainting after an unload).
   It is not held for a compiler: `bar-plugin-load' and
   `bar-plugin-reload' of a `.c' source compile it on the bar's own
   thread, and the reply says "building ...", not how that went. */
static Lisp_Object
cmacs_gowl_bar_command (const char *command, const char *args)
{
  GowlModuleManager *mgr;
  gchar *reply;

  /* The manager is asked for under the lock as well as the command;
     the reply is a copy, turned into a Lisp string after the release
     (nothing between the two can signal).  */
  cmacs_gowl_lock ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  reply = (mgr != NULL
           ? gowl_module_manager_dispatch_command (mgr, command, args)
           : NULL);
  cmacs_gowl_unlock ();

  if (reply == NULL)
    return Qnil;

  {
    Lisp_Object result = build_string (reply);

    g_free (reply);
    return result;
  }
}

DEFUN ("gowl-bar-plugins", Fgowl_bar_plugins, Sgowl_bar_plugins,
       0, 0, 0,
       doc: /* Return the bar's registered widget plugins as a string.
One line per plugin: its name, whether it is built in or was loaded
from a file, its version, and a description.  A quarantined plugin is
marked with the reason it is being held back. */)
  (void)
{
  GOWL_CHECK_RUNNING ();
  return cmacs_gowl_bar_command ("bar-plugins", NULL);
}

DEFUN ("gowl-bar-widgets", Fgowl_bar_widgets, Sgowl_bar_widgets,
       0, 0, 0,
       doc: /* Return the bar's laid-out widgets as a string.
One line per bar slot, then one per widget with its region, its spec
and its current label.  A widget marked [hidden] measured to nothing,
which for most widgets means it has nothing to show -- no battery on a
desktop, no wireless interface.  A widget missing entirely did not
resolve to a registered plugin.  */)
  (void)
{
  GOWL_CHECK_RUNNING ();
  return cmacs_gowl_bar_command ("bar-widgets", NULL);
}

DEFUN ("gowl-bar-plugin-load", Fgowl_bar_plugin_load,
       Sgowl_bar_plugin_load, 1, 1, 0,
       doc: /* Load the bar plugin at PATH.
PATH may be a compiled `.so' or a plain `.c' source, which is compiled
through crispy and cached.  A `.c' source is compiled in the background
and loaded when that is done.

Returns a status string. */)
  (Lisp_Object path)
{
  CHECK_STRING (path);
  GOWL_CHECK_RUNNING ();
  return cmacs_gowl_bar_command ("bar-plugin-load", SSDATA (path));
}

DEFUN ("gowl-bar-plugin-unload", Fgowl_bar_plugin_unload,
       Sgowl_bar_plugin_unload, 1, 1, 0,
       doc: /* Remove the bar plugin NAME and every widget using it.
The shared object stays mapped; see the containment section of the bar
documentation for why.

Returns a status string. */)
  (Lisp_Object name)
{
  CHECK_STRING (name);
  GOWL_CHECK_RUNNING ();
  return cmacs_gowl_bar_command ("bar-plugin-unload", SSDATA (name));
}

DEFUN ("gowl-bar-plugin-reload", Fgowl_bar_plugin_reload,
       Sgowl_bar_plugin_reload, 1, 1, 0,
       doc: /* Recompile and reload the bar plugin NAME.
Only meaningful for a plugin loaded from a file.  A `.c' source is
compiled in the background and loaded when that is done.

Returns a status string. */)
  (Lisp_Object name)
{
  CHECK_STRING (name);
  GOWL_CHECK_RUNNING ();
  return cmacs_gowl_bar_command ("bar-plugin-reload", SSDATA (name));
}

DEFUN ("gowl-bar-quarantined", Fgowl_bar_quarantined,
       Sgowl_bar_quarantined, 0, 0, 0,
       doc: /* Return the bar plugins being held back, and why.
A plugin is quarantined when it faults under the bar's guard, or when
it was mid-load the last time the session ended. */)
  (void)
{
  GOWL_CHECK_RUNNING ();
  return cmacs_gowl_bar_command ("bar-quarantined", NULL);
}

DEFUN ("gowl-bar-plugin-clear", Fgowl_bar_plugin_clear,
       Sgowl_bar_plugin_clear, 1, 1, 0,
       doc: /* Let the quarantined bar plugin NAME load again.
Use this after fixing whatever made it fault.

Returns a status string. */)
  (Lisp_Object name)
{
  CHECK_STRING (name);
  GOWL_CHECK_RUNNING ();
  return cmacs_gowl_bar_command ("bar-plugin-clear", SSDATA (name));
}

DEFUN ("gowl-bar-panel", Fgowl_bar_panel, Sgowl_bar_panel, 0, 1, 0,
       doc: /* Open the bar dropdown belonging to WIDGET.
WIDGET is a widget id as it appears in the bar's widget list, e.g.
"network" or "disk:/var".  With WIDGET nil, close whatever panel is
open.

Returns a status string. */)
  (Lisp_Object widget)
{
  GOWL_CHECK_RUNNING ();

  if (NILP (widget))
    return cmacs_gowl_bar_command ("bar-panel", NULL);

  CHECK_STRING (widget);
  return cmacs_gowl_bar_command ("bar-panel", SSDATA (widget));
}

DEFUN ("gowl-bar-notify", Fgowl_bar_notify, Sgowl_bar_notify, 1, 3, 0,
       doc: /* Show SUMMARY as an on-screen toast on the bar.
BODY is an optional detail line.  PANEL, when given, is the id of a bar
widget: the toast becomes clickable and opens that widget's dropdown,
which is how a notification hands you the thing that resolves it.

Toasts are drawn above fullscreen windows.  This is the compositor's
own overlay -- `cmacs-notify' still routes through D-Bus to whatever
notification daemon owns the session.

Returns a status string. */)
  (Lisp_Object summary, Lisp_Object body, Lisp_Object panel)
{
  GString *args;
  Lisp_Object result;

  CHECK_STRING (summary);
  GOWL_CHECK_RUNNING ();

  /* The IPC surface takes one string; `|' separates the three fields
     because a summary never legitimately contains one and quoting a
     nested encoding through an IPC line is not worth the complexity. */
  args = g_string_new (SSDATA (summary));
  if (!NILP (body) || !NILP (panel))
    {
      g_string_append_c (args, '|');
      if (!NILP (body))
        {
          CHECK_STRING (body);
          g_string_append (args, SSDATA (body));
        }
    }
  if (!NILP (panel))
    {
      CHECK_STRING (panel);
      g_string_append_c (args, '|');
      g_string_append (args, SSDATA (panel));
    }

  result = cmacs_gowl_bar_command ("bar-notify", args->str);
  g_string_free (args, TRUE);
  return result;
}

DEFUN ("gowl-bar-dismiss", Fgowl_bar_dismiss, Sgowl_bar_dismiss, 0, 0, 0,
       doc: /* Clear every on-screen bar toast, critical ones included. */)
  (void)
{
  GOWL_CHECK_RUNNING ();
  return cmacs_gowl_bar_command ("bar-dismiss", NULL);
}


/* ── Xwidget integration ─────────────────────────────────────────────
 *
 * When HAVE_XWIDGETS is enabled alongside HAVE_CMACS_GOWL, embedded
 * Wayland clients render as xwidget buffer content instead of floating
 * overlays.  The xwidget display engine (XWIDGET_GLYPH) handles
 * positioning and clipping automatically; we just provide the draw
 * and event callbacks.
 */

#ifdef HAVE_XWIDGETS

void
cmacs_gowl_xwidget_setup (struct xwidget *xw, GtkWidget *view_widget,
                          struct frame *frame)
{
  struct gowl_embed_view *view;
  struct wlr_surface *surface;
  GowlClient *c = (GowlClient *) xw->gowl_client;

  if (c == NULL || cmacs_gowl_compositor == NULL)
    return;

  /* Asked under the lock, which the dispatch thread holds while it
     marks the client destroyed: a client that has gone gets no
     view.  */
  cmacs_gowl_lock ();
  if (gowl_client_is_destroyed (c))
    {
      cmacs_gowl_unlock ();
      return;
    }

  /* A second view of the same xwidget (the buffer shown in another
     window) replaces the first.  Free the first properly -- its
     listeners are still on the surface -- but leave its widget alone,
     which belongs to the xwidget system.  */
  if (xw->gowl_view != NULL)
    {
      struct gowl_embed_view *old = xw->gowl_view;

      gowl_embed_view_set_widget (old, NULL);
      if (embed_views != NULL
          && g_hash_table_lookup (embed_views, c) == old)
        g_hash_table_remove (embed_views, c);
      gowl_embed_view_free (old);
      xw->gowl_view = NULL;
    }

  view = g_new0 (struct gowl_embed_view, 1);
  view->client = c;
  gowl_embed_view_set_widget (view, view_widget);
  view->emacs_frame = frame;
  view->view_w = xw->width;
  view->view_h = xw->height;
  view->xwidget_managed = TRUE;
  view->xw = xw;

  /* Configure the client to render at widget size, and listen for
     its commits.  Called from xwidget.c on the main thread: the
     client's state and the surface's signal lists are the dispatch
     thread's, so both halves go under the lock -- a wl_signal_add
     racing an emit on the other thread is a corrupted wl_list.  */
  cmacs_gowl_lock ();
  gowl_client_set_visible (c, FALSE);
  gowl_client_set_embedded (c, TRUE);
  gowl_client_set_border_width (c, 0);
  gowl_compositor_position_embedded (cmacs_gowl_compositor, c,
                                     0, 0, view->view_w, view->view_h);

  surface = gowl_client_get_wlr_surface (c);
  if (surface != NULL)
    {
      view->commit.notify = gowl_embed_view_on_commit;
      wl_signal_add (&surface->events.commit, &view->commit);
      view->destroy.notify = gowl_embed_view_on_surface_destroy;
      wl_signal_add (&surface->events.destroy, &view->destroy);
    }
  else
    {
      wl_list_init (&view->commit.link);
      wl_list_init (&view->destroy.link);
    }
  cmacs_gowl_unlock ();

  xw->gowl_view = view;

  if (embed_views == NULL)
    embed_views = g_hash_table_new (g_direct_hash, g_direct_equal);
  g_hash_table_insert (embed_views, c, view);

  /* Balances the lock taken for the destroyed-client check.  */
  cmacs_gowl_unlock ();
}

GtkWidget *
cmacs_gowl_xwidget_get_widget (struct xwidget *xw)
{
  struct gowl_embed_view *view = (struct gowl_embed_view *) xw->gowl_view;
  if (view == NULL)
    return NULL;
  return view->widget;
}

void
cmacs_gowl_xwidget_teardown (struct xwidget *xw)
{
  struct gowl_embed_view *view = (struct gowl_embed_view *) xw->gowl_view;
  GowlClient *c = (GowlClient *) xw->gowl_client;

  /* The view is NULL when the client went away by itself (the destroy
     idle already freed it and cleared this pointer) or when the
     xwidget was never displayed.  The client reference still has to
     go either way.  */
  if (view != NULL)
    {
      /* The xwidget system destroys the GtkWidget — don't double-free. */
      gowl_embed_view_set_widget (view, NULL);

      /* Only our own entry: the direct embed path keys the same table
         by the same client.  */
      if (embed_views != NULL && c != NULL
          && g_hash_table_lookup (embed_views, c) == view)
        g_hash_table_remove (embed_views, c);

      gowl_embed_view_free (view);
      xw->gowl_view = NULL;
    }

  if (c == NULL)
    return;
  xw->gowl_client = NULL;

  /* Close the Wayland client -- unless it is already destroyed, which
     gowl_client_is_destroyed says.  The reference taken
     in `gowl-make-xwidget' kept the object, not the surface: closing
     a destroyed client would reach its freed toplevel.  The reference
     goes under the lock as well, since it may be the last one.  */
  cmacs_gowl_lock ();
  if (cmacs_gowl_compositor != NULL
      && !gowl_client_is_destroyed (c))
    gowl_client_close (c);
  g_object_unref (c);
  cmacs_gowl_unlock ();
}

gboolean
cmacs_gowl_xwidget_draw_cb (GtkWidget *widget, cairo_t *cr, gpointer data)
{
  /* Look up the current xwidget view from the widget, not from the
     signal user data.  The view may have been recreated after a
     tab/workspace switch while the widget (and its signal handlers)
     survived.  */
  struct xwidget_view *xv
    = g_object_get_data (G_OBJECT (widget), XG_XWIDGET_VIEW);
  struct xwidget *xw;
  struct gowl_embed_view *view;
  (void) data;

  if (xv == NULL)
    return FALSE;

  xw = XXWIDGET (xv->model);
  view = (struct gowl_embed_view *) xw->gowl_view;

  if (view == NULL)
    return FALSE;

  /* Update view dimensions from xwidget (may have been resized). */
  view->view_w = xw->width;
  view->view_h = xw->height;

  return gowl_embed_view_draw (widget, cr, view);
}

gboolean
cmacs_gowl_xwidget_event_cb (GtkWidget *widget, GdkEvent *event,
                              gpointer data)
{
  struct xwidget_view *xv
    = g_object_get_data (G_OBJECT (widget), XG_XWIDGET_VIEW);
  struct xwidget *xw;
  struct gowl_embed_view *view;
  (void) data;

  if (xv == NULL)
    return FALSE;

  xw = XXWIDGET (xv->model);
  view = (struct gowl_embed_view *) xw->gowl_view;

  if (view == NULL)
    return FALSE;

  /* Update focus state for keyboard routing by the edit_widget
     forwarder.  GDK routes pointer events to the DrawingArea
     directly — they never reach the edit_widget — so the DrawingArea
     must manage the focus state here.  */
  switch (event->type)
    {
    case GDK_ENTER_NOTIFY:
      xwidget_gowl_set_focused_view (xv);
      cmacs_gowl_xwidget_keyboard_enter (xw);
      break;
    case GDK_LEAVE_NOTIFY:
      xwidget_gowl_clear_focused_view ();
      cmacs_gowl_xwidget_keyboard_leave ();
      break;
    case GDK_BUTTON_PRESS:
      /* Reinforce on click — enter may have been missed if the widget
         appeared under an already-stationary pointer. */
      xwidget_gowl_set_focused_view (xv);
      break;
    default:
      break;
    }

  return gowl_embed_view_event (widget, event, view);
}

DEFUN ("gowl-make-xwidget", Fgowl_make_xwidget, Sgowl_make_xwidget,
       3, 4, 0,
       doc: /* Create a gowl xwidget for CLIENT with size WIDTH x HEIGHT.
CLIENT is a gowl client object.  Optional BUFFER defaults to current buffer.
Returns an xwidget object suitable for use in display properties. */)
  (Lisp_Object client, Lisp_Object width, Lisp_Object height,
   Lisp_Object buffer)
{
  GowlClient *c;
  struct xwidget *xw;
  Lisp_Object val;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNAT (width);
  CHECK_FIXNAT (height);

  /* The "window is gone" refusal reads a flag the dispatch thread
     sets under the lock.  The xwidget is made after the release.  */
  count = cmacs_gowl_lock_scoped ();
  c = gowl_resolve_client (client);
  unbind_to (count, Qnil);

  val = cmacs_xwidget_allocate_gowl (buffer, XFIXNAT (width),
                                      XFIXNAT (height));
  xw = XXWIDGET (val);

  /* A reference, so the pointer stays an object for as long as the
     xwidget holds it; gowl_client_is_destroyed tells the teardown
     whether the Wayland side is still there.  Dropped in
     cmacs_gowl_xwidget_teardown.  */
  count = cmacs_gowl_lock_scoped ();
  xw->gowl_client = g_object_ref (c);
  return unbind_to (count, val);
}

#endif /* HAVE_XWIDGETS */


/* ══════════════════════════════════════════════════════════════════════
 * GObject sub-object accessors
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-seat", Fgowl_seat, Sgowl_seat, 0, 0, 0,
       doc: /* Return the GowlSeat GObject wrapping the Wayland seat.
Signals: "focus-changed".
Use gobject-connect to listen for focus changes. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlSeat *seat;

  GOWL_CHECK_RUNNING ();
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (seat)));
}

DEFUN ("gowl-cursor", Fgowl_cursor, Sgowl_cursor, 0, 0, 0,
       doc: /* Return the GowlCursor GObject.
Signals: "motion" (X Y, layout pixels, emitted when the cursor moves),
"button" (BUTTON STATE, an evdev code and 1 pressed / 0 released) and
"axis" (ORIENTATION DELTA, 0 vertical / 1 horizontal).  Handlers run
on the Lisp thread, queued from the compositor's.  Read-only property
"mode", as `gowl-cursor-mode' returns it. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlCursor *cursor;

  GOWL_CHECK_RUNNING ();
  cursor = gowl_compositor_get_cursor (cmacs_gowl_compositor);
  if (cursor == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (cursor)));
}

DEFUN ("gowl-keyboard-group", Fgowl_keyboard_group,
       Sgowl_keyboard_group, 0, 0, 0,
       doc: /* Return the GowlKeyboardGroup GObject.
Signals: "key", "modifiers".
Properties: repeat-rate, repeat-delay. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlKeyboardGroup *kb;

  GOWL_CHECK_RUNNING ();
  kb = gowl_compositor_get_keyboard_group (cmacs_gowl_compositor);
  if (kb == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (kb)));
}

DEFUN ("gowl-idle-manager", Fgowl_idle_manager,
       Sgowl_idle_manager, 0, 0, 0,
       doc: /* Return the GowlIdleManager GObject.
Signals: "idle", "resume".
Properties: timeout, state. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlIdleManager *mgr;

  GOWL_CHECK_RUNNING ();
  mgr = gowl_compositor_get_idle_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (mgr)));
}

DEFUN ("gowl-bar", Fgowl_bar, Sgowl_bar, 0, 0, 0,
       doc: /* Return the GowlBar GObject, or nil if no bar is active.
Signals: "render", "click".
Properties: height, visible. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlBar *bar;

  GOWL_CHECK_RUNNING ();
  bar = gowl_compositor_get_bar (cmacs_gowl_compositor);
  if (bar == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (bar)));
}


/* ══════════════════════════════════════════════════════════════════════
 * Swap / Zoom
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-swap-clients", Fgowl_swap_clients,
       Sgowl_swap_clients, 2, 2, 0,
       doc: /* Swap CLIENT1 and CLIENT2 positions in the tiling list.
Both arguments must be GowlClient GObjects.  The layout is
re-arranged on affected monitors after the swap. */)
  (Lisp_Object client1, Lisp_Object client2)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  gowl_compositor_swap_clients (cmacs_gowl_compositor,
                                gowl_resolve_client (client1),
                                gowl_resolve_client (client2));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-zoom-client", Fgowl_zoom_client,
       Sgowl_zoom_client, 0, 1, 0,
       doc: /* Promote CLIENT to master (head of tiling list).
If CLIENT is already master, promote the next visible tiled client.
If CLIENT is nil, operate on the focused client.
Floating clients are ignored. */)
  (Lisp_Object client)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c = NULL;

  GOWL_CHECK_RUNNING ();
  if (!NILP (client))
    c = gowl_resolve_client (client);
  gowl_compositor_zoom_client (cmacs_gowl_compositor, c);
  return unbind_to (lock_count, Qnil);
}


/* ══════════════════════════════════════════════════════════════════════
 * Cursor / Keyboard accessors
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-cursor-mode", Fgowl_cursor_mode,
       Sgowl_cursor_mode, 0, 0, 0,
       doc: /* Return the compositor's pointer interaction mode as an integer.
0 = normal, 1 = a button held over a window, 2 = moving a window,
3 = resizing one. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlCursor *cursor;

  GOWL_CHECK_RUNNING ();
  cursor = gowl_compositor_get_cursor (cmacs_gowl_compositor);
  if (cursor == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, make_fixnum (gowl_cursor_get_mode (cursor)));
}

DEFUN ("gowl-set-cursor-mode", Fgowl_set_cursor_mode,
       Sgowl_set_cursor_mode, 1, 1, 0,
       doc: /* Set the pointer interaction mode to MODE; only 0 is accepted.
0 ends a window move or resize in progress where the window is now (the
buttons still down come up normally).  A move or resize cannot be
started this way -- it needs a window and a button to follow -- so any
other MODE signals an error. */)
  (Lisp_Object mode)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlCursor *cursor;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (mode);
  if (XFIXNUM (mode) != 0)
    error ("gowl-set-cursor-mode: only 0 (end a move or resize) can be set");
  cursor = gowl_compositor_get_cursor (cmacs_gowl_compositor);
  if (cursor != NULL)
    gowl_cursor_set_mode (cursor, (gint) XFIXNUM (mode));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-keyboard-repeat-rate", Fgowl_keyboard_repeat_rate,
       Sgowl_keyboard_repeat_rate, 0, 0, 0,
       doc: /* Return the keyboard repeat rate (keys per second). */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlKeyboardGroup *kb;

  GOWL_CHECK_RUNNING ();
  kb = gowl_compositor_get_keyboard_group (cmacs_gowl_compositor);
  if (kb == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, make_fixnum (gowl_keyboard_group_get_repeat_rate (kb)));
}

DEFUN ("gowl-set-keyboard-repeat-rate", Fgowl_set_keyboard_repeat_rate,
       Sgowl_set_keyboard_repeat_rate, 1, 1, 0,
       doc: /* Set the keyboard repeat rate to RATE (keys per second). */)
  (Lisp_Object rate)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlKeyboardGroup *kb;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNAT (rate);
  kb = gowl_compositor_get_keyboard_group (cmacs_gowl_compositor);
  if (kb != NULL)
    gowl_keyboard_group_set_repeat_rate (kb, (gint) XFIXNAT (rate));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-keyboard-repeat-delay", Fgowl_keyboard_repeat_delay,
       Sgowl_keyboard_repeat_delay, 0, 0, 0,
       doc: /* Return the keyboard repeat delay in milliseconds. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlKeyboardGroup *kb;

  GOWL_CHECK_RUNNING ();
  kb = gowl_compositor_get_keyboard_group (cmacs_gowl_compositor);
  if (kb == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, make_fixnum (gowl_keyboard_group_get_repeat_delay (kb)));
}

DEFUN ("gowl-set-keyboard-repeat-delay", Fgowl_set_keyboard_repeat_delay,
       Sgowl_set_keyboard_repeat_delay, 1, 1, 0,
       doc: /* Set the keyboard repeat delay to DELAY milliseconds. */)
  (Lisp_Object delay)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlKeyboardGroup *kb;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNAT (delay);
  kb = gowl_compositor_get_keyboard_group (cmacs_gowl_compositor);
  if (kb != NULL)
    gowl_keyboard_group_set_repeat_delay (kb, (gint) XFIXNAT (delay));
  return unbind_to (lock_count, Qnil);
}


/* ══════════════════════════════════════════════════════════════════════
 * IPC
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-ipc-push-event", Fgowl_ipc_push_event,
       Sgowl_ipc_push_event, 1, 1, 0,
       doc: /* Push EVENT-STRING to all connected IPC subscribers.
The string is sent as-is on the IPC event channel. */)
  (Lisp_Object event_string)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlIpc *ipc;

  GOWL_CHECK_RUNNING ();
  CHECK_STRING (event_string);
  ipc = gowl_compositor_get_ipc (cmacs_gowl_compositor);
  if (ipc != NULL)
    gowl_ipc_push_event (ipc, "%s", SSDATA (event_string));
  return unbind_to (lock_count, Qnil);
}


/* ══════════════════════════════════════════════════════════════════════
 * Input injection
 * ══════════════════════════════════════════════════════════════════════ */

/* Synthetic input is refused while the session is locked or something
   (a launcher, an X11 popup) holds the keyboard -- the same gate
   gowl_compositor_send_key_to_client() applies.  These DEFUNs went to
   the seat with no check, so keys an agent typed while the screen was
   locked landed in the lock surface.  Called under the scoped lock,
   so the error unwinds through it.

   Not asked for a release.  The press may be what opened the menu that
   now holds the keyboard, and refusing its release left the button in
   the compositor's held list with the pointer grab still running; a
   release alone types and clicks nothing.  */
static void
cmacs_gowl_check_input_allowed (const char *what)
{
  if (gowl_compositor_is_locked (cmacs_gowl_compositor))
    error ("%s: refused, the session is locked", what);
  if (gowl_compositor_keyboard_is_grabbed (cmacs_gowl_compositor))
    error ("%s: refused, a launcher or popup holds the keyboard", what);
}

DEFUN ("gowl-send-key", Fgowl_send_key, Sgowl_send_key, 2, 2, 0,
       doc: /* Send a synthetic key event to the focused surface.
KEYCODE is the XKB keycode, which is the evdev code plus 8 (Escape is
9); a keycode below 8 is ignored.  PRESSED is non-nil for press, nil
for release.  A press signals an error while the session is locked or a
launcher or popup holds the keyboard; a release always goes through. */)
  (Lisp_Object keycode, Lisp_Object pressed)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlSeat *seat;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNAT (keycode);
  if (!NILP (pressed))
    cmacs_gowl_check_input_allowed ("gowl-send-key");
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    gowl_seat_send_key (seat, (guint32) XFIXNAT (keycode), !NILP (pressed));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-send-mouse-move", Fgowl_send_mouse_move,
       Sgowl_send_mouse_move, 2, 2, 0,
       doc: /* Move the pointer to X, Y in output-layout pixels.
This is pointer motion, as from a real device: pointer focus, sloppy
focus, a client's pointer lock or confinement and the compositor's
own confinement all apply, and a point outside the layout is clamped
to its edge.  Signals an error while the session is locked. */)
  (Lisp_Object x, Lisp_Object y)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (x);
  CHECK_NUMBER (y);
  /* Through the compositor's inject path, not the seat's: the seat
     function warped with wlr_cursor_warp_absolute, which takes 0..1
     device coordinates, so every point past (1, 1) landed in the
     bottom-right corner -- and it never resolved pointer focus, so the
     next click went to whatever had it before.  A move over a launcher
     or an X11 menu is fine, so only the lock refuses. */
  if (gowl_compositor_is_locked (cmacs_gowl_compositor))
    error ("gowl-send-mouse-move: refused, the session is locked");
  gowl_compositor_inject_pointer_warp (cmacs_gowl_compositor,
                                       XFLOATINT (x), XFLOATINT (y));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-send-mouse-button", Fgowl_send_mouse_button,
       Sgowl_send_mouse_button, 2, 2, 0,
       doc: /* Send a synthetic mouse button event.
BUTTON is the evdev button code (272 is the left button).  PRESSED is
non-nil for press, nil for release.  The click goes through the
compositor's own button handling, as a real one does: focus on click,
the bar, mouse bindings and the end of a window drag all see it.
A press signals an error while the session is locked or a launcher or
popup holds the keyboard; a release always goes through, so a button
whose press opened a menu does not stay down. */)
  (Lisp_Object button, Lisp_Object pressed)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNAT (button);
  if (!NILP (pressed))
    cmacs_gowl_check_input_allowed ("gowl-send-mouse-button");
  /* Not straight to the seat (gowl_seat_send_mouse_button), which
     skipped the compositor's held-button record, its grabs and every
     binding. */
  gowl_compositor_inject_button (cmacs_gowl_compositor,
                                 (guint32) XFIXNAT (button),
                                 !NILP (pressed));
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-send-scroll", Fgowl_send_scroll,
       Sgowl_send_scroll, 2, 2, 0,
       doc: /* Scroll by DX, DY wheel notches (positive is right, down).
A fraction scrolls part of a notch.  Signals an error while the
session is locked or a launcher or popup holds the keyboard. */)
  (Lisp_Object dx, Lisp_Object dy)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  double ddx, ddy;

  GOWL_CHECK_RUNNING ();
  CHECK_NUMBER (dx);
  CHECK_NUMBER (dy);
  /* The same gate as the button: this one had none, so an agent's
     scroll still reached the window that held pointer focus behind
     the lock. */
  cmacs_gowl_check_input_allowed ("gowl-send-scroll");
  ddx = XFLOATINT (dx);
  ddy = XFLOATINT (dy);
  /* 15 surface units and 120 value120 per notch: what libinput
     reports for one click of a wheel. */
  if (ddy != 0.0)
    gowl_compositor_inject_axis (cmacs_gowl_compositor, FALSE,
                                 ddy * 15.0, (gint) (ddy * 120.0));
  if (ddx != 0.0)
    gowl_compositor_inject_axis (cmacs_gowl_compositor, TRUE,
                                 ddx * 15.0, (gint) (ddx * 120.0));
  return unbind_to (lock_count, Qnil);
}


/* ══════════════════════════════════════════════════════════════════════
 * Screenshots
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-screenshot-monitor", Fgowl_screenshot_monitor,
       Sgowl_screenshot_monitor, 0, 1, 0,
       doc: /* Capture a screenshot of MONITOR (or focused monitor).
MONITOR is a GowlMonitor object or nil for the focused monitor.
Returns a list (WIDTH HEIGHT DATA) where DATA is a unibyte string
of RGBA pixel data, or nil on failure. */)
  (Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GError *err = NULL;
  GBytes *bytes;
  gint w, h;
  const gchar *name = NULL;

  GOWL_CHECK_RUNNING ();

  if (!NILP (monitor))
    {
      GowlMonitor *mon = gowl_resolve_monitor (monitor);
      struct wlr_output *output = gowl_monitor_get_wlr_output (mon);
      if (output != NULL)
        name = output->name;
    }

  bytes = gowl_compositor_screenshot_output (cmacs_gowl_compositor,
                                              name, &w, &h, &err);
  if (bytes == NULL)
    {
      if (err != NULL)
        {
          Lisp_Object msg = build_string (err->message);
          g_error_free (err);
          xsignal1 (Qgowl_error, msg);
        }
      return unbind_to (lock_count, Qnil);
    }

  {
    gsize size;
    const guint8 *data = g_bytes_get_data (bytes, &size);
    Lisp_Object str = make_unibyte_string ((const char *) data, size);
    g_bytes_unref (bytes);
    return unbind_to (lock_count, list3 (make_fixnum (w), make_fixnum (h), str));
  }
}


/* ══════════════════════════════════════════════════════════════════════
 * Clipboard
 * ══════════════════════════════════════════════════════════════════════ */

/* Answer a read of the clipboard (CLIPBOARD true) or the primary
   selection on gowl's seat locally when that is the right thing to do,
   storing the answer in *TEXT and returning true; otherwise return
   false and leave *TEXT alone, for the caller to read over Wayland.

   Reading a selection over Wayland means asking the owning client to
   write it into a pipe, and waiting.  When the owner is this process
   -- Emacs's own frames, or a GTK widget it hosts (a gsurf page) --
   the client that has to answer is GDK, on this very thread, which is
   blocked in the wait.  It could only answer once the wait gave up:
   a three-second stall, then nil, which callers read as "the
   clipboard is empty" -- the edit field then restored that empty
   clipboard over the user's copy.

   gowl says who owns it (gowl_seat_get_clipboard_owner), under the
   gowl lock:

     NONE          no selection: *TEXT is nil, nothing to read.
     CLIENT, us    read through pgtk (`pgtk-get-selection-internal'),
                   which answers its own selection without Wayland --
                   when Emacs's GDK display is gowl's own socket.  In
                   a nested session Emacs's frames are on the PARENT
                   compositor and pgtk cannot read gowl's clipboard,
                   so that case goes over Wayland as before.
     anything else another client, a clipboard manager (data-control),
                   or gowl's own source: an ordinary read, which waits
                   on another thread or process, never on this one.

   GDK's record of owning a selection is no longer consulted: it was
   the fallback for "gowl cannot name an owner", which was gowl's own
   source, and it could be stale.

   May signal (from the pgtk side); the caller holds no lock.  */
static bool
cmacs_gowl_read_own_selection (bool clipboard, Lisp_Object *text)
{
  GowlSelectionOwnerKind kind = GOWL_SELECTION_OWNER_NONE;
  pid_t owner = -1;

  if (cmacs_gowl_compositor == NULL)
    return false;

  cmacs_gowl_lock ();
  {
    GowlSeat *seat = gowl_compositor_get_seat (cmacs_gowl_compositor);

    if (seat != NULL)
      kind = (clipboard ? gowl_seat_get_clipboard_owner (seat, &owner)
              : gowl_seat_get_primary_owner (seat, &owner));
  }
  cmacs_gowl_unlock ();

  if (kind == GOWL_SELECTION_OWNER_NONE)
    {
      *text = Qnil;
      return true;
    }
  if (kind != GOWL_SELECTION_OWNER_CLIENT || owner != getpid ())
    return false;

#if defined (HAVE_PGTK) && defined (GDK_WINDOWING_WAYLAND)
  {
    Lisp_Object selection = clipboard ? QCLIPBOARD : QPRIMARY;
    GdkDisplay *dpy = gdk_display_get_default ();
    const gchar *dpy_name;
    gchar *socket;
    bool same_display;
    Lisp_Object value;

    if (dpy == NULL || !GDK_IS_WAYLAND_DISPLAY (dpy))
      return false;

    cmacs_gowl_lock ();
    socket = g_strdup (gowl_compositor_get_socket_name (cmacs_gowl_compositor));
    cmacs_gowl_unlock ();
    dpy_name = gdk_display_get_name (dpy);
    same_display = (socket != NULL && dpy_name != NULL
                    && (strcmp (socket, dpy_name) == 0
                        || g_str_has_suffix (dpy_name, socket)));
    g_free (socket);
    if (!same_display)
      return false;

    value = Fpgtk_get_selection_internal (selection, QUTF8_STRING,
                                          Qnil, Qnil);
    *text = STRINGP (value) ? value : Qnil;
    return true;
  }
#else
  return false;
#endif
}

DEFUN ("gowl-clipboard-get", Fgowl_clipboard_get,
       Sgowl_clipboard_get, 0, 0, 0,
       doc: /* Get the current Wayland clipboard text, or nil.
When this Emacs owns the clipboard, the text comes from Emacs's own
selection (`pgtk-get-selection-internal') rather than over Wayland,
where this thread would be waiting on itself.  nil means the clipboard
holds no text.  */)
  (void)
{
  GowlSeat *seat;
  gchar *text;
  gint fd;
  Lisp_Object own;

  GOWL_CHECK_RUNNING ();
  if (cmacs_gowl_read_own_selection (true, &own))
    return own;

  /* The lock covers asking the owner and flushing the request; the
     read that follows waits on the owning client, which can only
     answer while the dispatch thread is free to run it.  Holding the
     lock across the read is a deadlock; holding it across nothing is
     the race.  A plain lock rather than the scoped one: nothing
     between the two lines can signal, and the release has to come
     BEFORE the read, not at the end of the call.  */
  cmacs_gowl_lock ();
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  fd = seat != NULL ? gowl_seat_open_clipboard (seat) : -1;
  cmacs_gowl_unlock ();
  text = gowl_seat_read_selection_fd (fd);
  if (text == NULL)
    return Qnil;
  {
    Lisp_Object result = build_string (text);
    g_free (text);
    return result;
  }
}

DEFUN ("gowl-clipboard-transient-p", Fgowl_clipboard_transient_p,
       Sgowl_clipboard_transient_p, 0, 0, 0,
       doc: /* Return t if the current clipboard asks not to be kept.
That is a clipboard whose source offers the
`x-kde-passwordManagerHint' type: a password manager's copy (KeePassXC
marks one), or a gabbrev expansion on its way to a paste.  A
clipboard history, or a kill ring, should not keep it.  Returns nil
when it is an ordinary clipboard, when there is none, or when gowl is
not running.  Asks the compositor only; reads no clipboard data.  */)
  (void)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlSeat *seat;
  bool transient = false;

  if (cmacs_gowl_compositor != NULL)
    {
      seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
      transient = seat != NULL && gowl_seat_clipboard_is_transient (seat);
    }
  return unbind_to (count, transient ? Qt : Qnil);
}

DEFUN ("gowl-clipboard-set", Fgowl_clipboard_set,
       Sgowl_clipboard_set, 1, 1, 0,
       doc: /* Set the Wayland clipboard to TEXT. */)
  (Lisp_Object text)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlSeat *seat;
  gchar *utf8;

  GOWL_CHECK_RUNNING ();
  CHECK_STRING (text);
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    {
      /* UTF-8, as the transient setter sends: SSDATA is Emacs's
         internal encoding, which differs for raw bytes and unibyte
         strings, and the clipboard is offered as
         text/plain;charset=utf-8.  */
      utf8 = cmacs_dispatch_string_to_utf8 (text);
      gowl_seat_set_clipboard (seat, utf8);
      g_free (utf8);
    }
  return unbind_to (lock_count, Qnil);
}

DEFUN ("gowl-clipboard-get-data", Fgowl_clipboard_get_data,
       Sgowl_clipboard_get_data, 1, 1, 0,
       doc: /* Return the clipboard's form MIME as a unibyte string, or nil.
MIME is a type the clipboard offers, such as "image/png"; see
`gowl-clipboard-mime-types'.  nil when there is no clipboard, it does
not offer MIME, or the read fails (more than 16 MiB, or 5 seconds).
A clipboard this Emacs owns is not read this way -- that would wait on
this very thread -- and gives nil; use `gowl-clipboard-get' for its
text.  */)
  (Lisp_Object mime)
{
  GowlSeat *seat;
  GBytes *bytes;
  gint fd;
  pid_t owner = -1;
  GowlSelectionOwnerKind kind = GOWL_SELECTION_OWNER_NONE;
  Lisp_Object result;

  GOWL_CHECK_RUNNING ();
  CHECK_STRING (mime);
  /* As `gowl-clipboard-get': lock the ask, not the wait.  */
  cmacs_gowl_lock ();
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    kind = gowl_seat_get_clipboard_owner (seat, &owner);
  fd = (seat != NULL
        && !(kind == GOWL_SELECTION_OWNER_CLIENT && owner == getpid ())
        ? gowl_seat_open_clipboard_mime (seat, SSDATA (mime)) : -1);
  cmacs_gowl_unlock ();
  bytes = gowl_seat_read_selection_fd_bytes (fd);
  if (bytes == NULL)
    return Qnil;
  {
    gsize len;
    const char *data = g_bytes_get_data (bytes, &len);

    result = make_unibyte_string (data != NULL ? data : "", len);
  }
  g_bytes_unref (bytes);
  return result;
}

DEFUN ("gowl-clipboard-mime-types", Fgowl_clipboard_mime_types,
       Sgowl_clipboard_mime_types, 0, 0, 0,
       doc: /* Return the MIME types the clipboard offers, or nil.
In the source's order, without the password-manager hint
\(`gowl-clipboard-transient-p' says whether it is there).  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlSeat *seat;
  gchar **types = NULL;
  Lisp_Object result = Qnil;
  gint i;

  GOWL_CHECK_RUNNING ();
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    types = gowl_seat_get_clipboard_mime_types (seat, NULL);
  if (types != NULL)
    {
      for (i = (gint) g_strv_length (types) - 1; i >= 0; i--)
        result = Fcons (build_string (types[i]), result);
      g_strfreev (types);
    }
  return unbind_to (lock_count, result);
}

/* The time one `gowl-clipboard-snapshot' may spend waiting on the
   clipboard's owner, ALL its forms together.  gowl's own reader gives
   every read GOWL_SEAT_CLIPBOARD_READ_TIMEOUT_MS of its own, which for a
   snapshot of N forms was N times that with Emacs's thread blocked (the
   edit field and the AI field snapshot before they open).  */
#define CMACS_GOWL_CLIPBOARD_SNAPSHOT_BUDGET_MS \
  GOWL_SEAT_CLIPBOARD_READ_TIMEOUT_MS

/* Read all of FD (from gowl_seat_open_clipboard_mime, or -1) until
   end of file, with nothing held: the owner answers through the
   dispatch thread.  Gives up at DEADLINE (monotonic microseconds),
   setting *TIMED_OUT, or past MAX_BYTES.  Closes FD.  Returns the
   bytes, or NULL when nothing usable was read.  The same bounds as
   gowl_seat_read_selection_fd_bytes, except that the deadline is the
   caller's, so several reads can share one.  */
static GString *
cmacs_gowl_read_selection_until (gint fd, gint64 deadline, gsize max_bytes,
                                 gboolean *timed_out)
{
  GString *buf;
  gchar tmp[4096];
  gboolean failed = FALSE;

  *timed_out = FALSE;
  if (fd < 0)
    return NULL;
  buf = g_string_new (NULL);
  for (;;)
    {
      struct pollfd pfd;
      gint64 left = (deadline - g_get_monotonic_time ()) / 1000;
      ssize_t n;
      int ready;

      if (left <= 0)
        {
          *timed_out = TRUE;
          failed = TRUE;
          break;
        }
      pfd.fd = fd;
      pfd.events = POLLIN;
      pfd.revents = 0;
      ready = poll (&pfd, 1, left > G_MAXINT ? G_MAXINT : (int) left);
      if (ready < 0)
        {
          if (errno == EINTR)
            continue;
          failed = TRUE;
          break;
        }
      if (ready == 0)
        continue;               /* the deadline check above ends it */
      n = read (fd, tmp, sizeof tmp);
      if (n < 0 && errno == EINTR)
        continue;
      if (n < 0)
        {
          failed = TRUE;
          break;
        }
      if (n == 0)
        break;                  /* the owner closed: that is all of it */
      if (buf->len + (gsize) n > max_bytes)
        {
          failed = TRUE;
          break;
        }
      g_string_append_len (buf, tmp, n);
    }
  close (fd);
  if (failed)
    {
      g_string_free (buf, TRUE);
      return NULL;
    }
  return buf;
}

DEFUN ("gowl-clipboard-snapshot", Fgowl_clipboard_snapshot,
       Sgowl_clipboard_snapshot, 0, 0, 0,
       doc: /* Save the whole clipboard, to put back with `gowl-clipboard-restore'.
Returns nil when there is no clipboard.  Otherwise a list
  (gowl-clipboard-snapshot TRANSIENT FORMS)
where TRANSIENT is non-nil when the clipboard offered the
password-manager hint, and FORMS is a list of (MIME . BYTES), one per
type the clipboard offers, BYTES a unibyte string.  A form that cannot
be read (too big, too slow) is left out; FORMS is empty when none
could be.

The whole snapshot has one time limit, not one per form: the reads
are made in the clipboard's order of preference, and the first one
still unanswered when the time is up ends the snapshot with the forms
read so far.  The wait blocks this Emacs, and a slow owner offering
twenty forms must not freeze it for twenty limits.

Saving the text alone (`gowl-clipboard-get') loses a copied image or
file outright -- it is nil for them -- and a rich copy comes back as
plain text.  When this Emacs owns the clipboard, its text is the one
form (read through Emacs, as `gowl-clipboard-get' does).  */)
  (void)
{
  GowlSeat *seat;
  gchar **types = NULL;
  gboolean transient = FALSE;
  Lisp_Object own, forms = Qnil;
  gint64 deadline;
  gsize budget;
  gint i;

  GOWL_CHECK_RUNNING ();
  if (cmacs_gowl_read_own_selection (true, &own))
    {
      if (NILP (own))
        {
          /* No clipboard, or Emacs's own with no text */
          Lisp_Object kinds = Fgowl_clipboard_mime_types ();
          if (NILP (kinds))
            return Qnil;
          return list3 (Qgowl_clipboard_snapshot, Qnil, Qnil);
        }
      return list3 (Qgowl_clipboard_snapshot, Qnil,
                    list1 (Fcons (build_string ("text/plain;charset=utf-8"),
                                  ENCODE_UTF_8 (own))));
    }

  cmacs_gowl_lock ();
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    types = gowl_seat_get_clipboard_mime_types (seat, &transient);
  cmacs_gowl_unlock ();
  if (types == NULL)
    return Qnil;

  /* One form at a time, each read as `gowl-clipboard-get' reads: the
     ask under the lock, the wait without it.  In the clipboard's order
     (its preferred form first), so a snapshot cut short by the
     deadline keeps the forms that matter most; consed in reverse and
     put back in order at the end.  */
  deadline = g_get_monotonic_time ()
             + (gint64) CMACS_GOWL_CLIPBOARD_SNAPSHOT_BUDGET_MS * 1000;
  budget = GOWL_SEAT_CLIPBOARD_SNAPSHOT_MAX_BYTES;
  for (i = 0; types[i] != NULL; i++)
    {
      GString *buf;
      gint fd;
      gboolean timed_out = FALSE;

      cmacs_gowl_lock ();
      seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
      fd = seat != NULL ? gowl_seat_open_clipboard_mime (seat, types[i]) : -1;
      cmacs_gowl_unlock ();
      buf = cmacs_gowl_read_selection_until (fd, deadline, budget,
                                             &timed_out);
      if (buf != NULL)
        {
          budget -= buf->len;
          forms = Fcons (Fcons (build_string (types[i]),
                                make_unibyte_string (buf->str, buf->len)),
                         forms);
          g_string_free (buf, TRUE);
        }
      /* An owner that has not answered by now is not going to answer
         the next form any faster: stop, rather than wait again.  */
      if (timed_out)
        break;
    }
  g_strfreev (types);
  return list3 (Qgowl_clipboard_snapshot, transient ? Qt : Qnil,
                Fnreverse (forms));
}

DEFUN ("gowl-clipboard-restore", Fgowl_clipboard_restore,
       Sgowl_clipboard_restore, 1, 2, 0,
       doc: /* Put back a clipboard saved by `gowl-clipboard-snapshot'.
SNAPSHOT nil (there was no clipboard) clears the clipboard.  A snapshot
with no forms (nothing could be read) leaves the clipboard alone: there
is nothing to put back, and an empty text would only replace what is
there.  Otherwise every form goes back as it was, marked transient when
it was transient, or when TRANSIENT is non-nil.  Returns t when the
clipboard was set or cleared, nil when it was left alone.  */)
  (Lisp_Object snapshot, Lisp_Object transient)
{
  specpdl_ref lock_count;
  GowlSeat *seat;
  GPtrArray *mimes, *datas;
  Lisp_Object forms, tail;
  bool mark;

  GOWL_CHECK_RUNNING ();
  if (!NILP (snapshot)
      && !(CONSP (snapshot) && EQ (XCAR (snapshot), Qgowl_clipboard_snapshot)
           && CONSP (XCDR (snapshot)) && CONSP (XCDR (XCDR (snapshot)))))
    wrong_type_argument (Qgowl_clipboard_snapshot, snapshot);

  /* Everything checked and copied out before the lock: nothing below
     it can signal.  */
  mimes = g_ptr_array_new_with_free_func (g_free);
  datas = g_ptr_array_new_with_free_func ((GDestroyNotify) g_bytes_unref);
  mark = !NILP (transient);
  if (!NILP (snapshot))
    {
      mark = mark || !NILP (XCAR (XCDR (snapshot)));
      forms = XCAR (XCDR (XCDR (snapshot)));
      for (tail = forms; CONSP (tail); tail = XCDR (tail))
        {
          Lisp_Object form = XCAR (tail);

          if (!CONSP (form) || !STRINGP (XCAR (form))
              || !STRINGP (XCDR (form)))
            {
              g_ptr_array_unref (mimes);
              g_ptr_array_unref (datas);
              wrong_type_argument (Qgowl_clipboard_snapshot, snapshot);
            }
          g_ptr_array_add (mimes, g_strdup (SSDATA (XCAR (form))));
          g_ptr_array_add (datas, g_bytes_new (SDATA (XCDR (form)),
                                               SBYTES (XCDR (form))));
        }
      if (mimes->len == 0)
        {
          g_ptr_array_unref (mimes);
          g_ptr_array_unref (datas);
          return Qnil;
        }
    }

  lock_count = cmacs_gowl_lock_scoped ();
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    {
      if (mimes->len == 0)
        gowl_seat_clear_clipboard (seat);
      else
        gowl_seat_set_clipboard_offers (seat,
                                        (const gchar * const *) mimes->pdata,
                                        (GBytes * const *) datas->pdata,
                                        mimes->len, mark);
    }
  g_ptr_array_unref (mimes);
  g_ptr_array_unref (datas);
  return unbind_to (lock_count, seat != NULL ? Qt : Qnil);
}

DEFUN ("gowl-primary-selection-get", Fgowl_primary_selection_get,
       Sgowl_primary_selection_get, 0, 0, 0,
       doc: /* Get the current Wayland primary selection text, or nil.
As `gowl-clipboard-get', a primary selection this Emacs owns is read
through Emacs itself.  */)
  (void)
{
  GowlSeat *seat;
  gchar *text;
  gint fd;
  Lisp_Object own;

  GOWL_CHECK_RUNNING ();
  /* As `gowl-clipboard-get': our own selection through Emacs, and
     otherwise lock the ask, not the wait.  */
  if (cmacs_gowl_read_own_selection (false, &own))
    return own;
  cmacs_gowl_lock ();
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  fd = seat != NULL ? gowl_seat_open_primary_selection (seat) : -1;
  cmacs_gowl_unlock ();
  text = gowl_seat_read_selection_fd (fd);
  if (text == NULL)
    return Qnil;
  {
    Lisp_Object result = build_string (text);
    g_free (text);
    return result;
  }
}

DEFUN ("gowl-primary-selection-set", Fgowl_primary_selection_set,
       Sgowl_primary_selection_set, 1, 1, 0,
       doc: /* Set the Wayland primary selection to TEXT. */)
  (Lisp_Object text)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlSeat *seat;

  GOWL_CHECK_RUNNING ();
  CHECK_STRING (text);
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    gowl_seat_set_primary_selection (seat, SSDATA (text));
  return unbind_to (lock_count, Qnil);
}


/* ══════════════════════════════════════════════════════════════════════
 * Rounded corners
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-set-corner-radius", Fgowl_set_corner_radius,
       Sgowl_set_corner_radius, 1, 1, 0,
       doc: /* Set the corner radius for rounded window borders.
RADIUS is a non-negative integer (pixels).  Requires the
roundcorners module to be enabled.
Returns t on success, signals `gowl-error' if the module is not loaded. */)
  (Lisp_Object radius)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GHashTable *inner, *outer;
  GowlModuleManager *mgr;
  gchar radstr[16];

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNAT (radius);

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);

  g_snprintf (radstr, sizeof (radstr), "%"pI"d", XFIXNAT (radius));

  inner = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (inner, (gpointer) "radius", (gpointer) radstr);

  outer = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (outer, (gpointer) "roundcorners", inner);
  gowl_module_manager_configure_all (mgr, outer);
  /* Force re-render all clients */
  gowl_compositor_arrange (cmacs_gowl_compositor,
      gowl_compositor_get_monitors (cmacs_gowl_compositor)
          ? GOWL_MONITOR (gowl_compositor_get_monitors (
                cmacs_gowl_compositor)->data)
          : NULL);

  g_hash_table_unref (outer);
  g_hash_table_unref (inner);

  return unbind_to (lock_count, Qt);
}

DEFUN ("gowl-corner-radius", Fgowl_corner_radius,
       Sgowl_corner_radius, 0, 0, 0,
       doc: /* Return the current corner radius, or nil if roundcorners
module is not active. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GowlModule *mod;

  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  mod = gowl_module_manager_find_module (mgr, "roundcorners");
  if (mod == NULL || !GOWL_IS_CLIENT_DECORATOR (mod))
    return unbind_to (lock_count, Qnil);

  return unbind_to (lock_count, make_fixnum (
      gowl_client_decorator_get_corner_radius (
          GOWL_CLIENT_DECORATOR (mod))));
}


/* ══════════════════════════════════════════════════════════════════════
 * Clipboard sync (Wayland ↔ Emacs kill-ring)
 * ══════════════════════════════════════════════════════════════════════ */

/* Idle callback — runs on Emacs main thread via GMainContext. */
static gboolean
clipboard_push_idle (gpointer user_data)
{
  gchar *text = (gchar *)user_data;
  gchar *elisp;

  if (text == NULL || text[0] == '\0')
    {
      g_free (text);
      return G_SOURCE_REMOVE;
    }

  /* Escape text for embedding in a Lisp string literal:
     backslash and double-quote need escaping. */
  {
    GString *esc = g_string_sized_new (strlen (text) + 16);
    const gchar *p;

    for (p = text; *p != '\0'; p++)
      {
        if (*p == '\\' || *p == '"')
          g_string_append_c (esc, '\\');
        g_string_append_c (esc, *p);
      }

    elisp = g_strdup_printf (
        "(cmacs-gowl--on-clipboard-changed \"%s\")", esc->str);
    g_string_free (esc, TRUE);
  }
  g_free (cmacs_dispatch_eval (elisp, NULL));
  g_free (elisp);
  g_free (text);

  return G_SOURCE_REMOVE;
}

/* The clipboard went empty (its owner exited): Lisp forgets the text
   it last pushed, so the next copy of that same text is a kill again.
   Idle callback on Emacs's main thread.  */
static gboolean
clipboard_cleared_idle (gpointer user_data)
{
  (void) user_data;
  g_free (cmacs_dispatch_eval ("(cmacs-gowl--on-clipboard-cleared)", NULL));
  return G_SOURCE_REMOVE;
}

/* Async read completion — runs on compositor dispatch thread,
   called from the fd-watch callback inside gowl-seat.c.  @text is
   allocated by the async helper and transferred to us; hand it off
   to the Emacs idle callback which will g_free it. */
static void
on_clipboard_read_done (gchar *text, gpointer user_data)
{
  (void)user_data;
  if (text != NULL)
    g_idle_add (clipboard_push_idle, text);
}

/* Signal handler — runs on compositor dispatch thread.
   We MUST NOT read the clipboard synchronously here: the signal
   fires from inside on_request_set_sel before the wl dispatch cycle
   has flushed the wl_data_source.send event to the owning client,
   so a blocking read would deadlock (or, with the write end already
   closed by wlr, return EOF with no data).  Instead, schedule an
   async read via an fd watch — the fd-watch fires later in the same
   dispatch loop, after the client has been given a chance to write. */
static void
on_clipboard_changed (GowlSeat *seat, gpointer user_data)
{
  struct wl_event_loop *loop;
  struct wl_display *wl_dpy;

  (void)user_data;

  if (cmacs_gowl_compositor == NULL)
    return;
  /* Marked "do not keep" (a password manager's copy, a gabbrev
     expansion on its way to a paste): not a kill. */
  if (gowl_seat_clipboard_is_transient (seat))
    return;
  /* Gone: announced since its owner going away is (gowl's
     on_seat_set_sel); nothing to read, but Lisp's memory of it goes.  */
  if (gowl_seat_get_clipboard_owner (seat, NULL)
      == GOWL_SELECTION_OWNER_NONE)
    {
      g_idle_add (clipboard_cleared_idle, NULL);
      return;
    }
  wl_dpy = gowl_compositor_get_wl_display (cmacs_gowl_compositor);
  if (wl_dpy == NULL)
    return;
  loop = wl_display_get_event_loop (wl_dpy);
  if (loop == NULL)
    return;

  (void) gowl_seat_read_clipboard_async (seat, loop,
                                          on_clipboard_read_done, NULL);
}

/* Only connected when `gowl-clipboard-watch' was given PRIMARY: a
   selection is "what is selected", not "what was copied", and pushing
   it made every region -- Emacs's own, through `select-active-regions',
   one per command while it grew -- and every mouse selection in a
   terminal (a password printed there) a kill.  Emacs's own selections
   are skipped even then.  */
static void
on_primary_selection_changed (GowlSeat *seat, gpointer user_data)
{
  struct wl_event_loop *loop;
  struct wl_display *wl_dpy;
  pid_t owner = -1;

  (void)user_data;

  if (cmacs_gowl_compositor == NULL)
    return;
  if (gowl_seat_get_primary_owner (seat, &owner)
      != GOWL_SELECTION_OWNER_CLIENT
      || owner == getpid ())
    return;
  wl_dpy = gowl_compositor_get_wl_display (cmacs_gowl_compositor);
  if (wl_dpy == NULL)
    return;
  loop = wl_display_get_event_loop (wl_dpy);
  if (loop == NULL)
    return;

  (void) gowl_seat_read_primary_selection_async (seat, loop,
                                                  on_clipboard_read_done,
                                                  NULL);
}

/* Connects the watch `gowl-clipboard-watch' asked for to this
   compositor's seat, if it is not connected already; with PRIMARY off,
   takes the primary handler away.  Called under the gowl lock, or
   before the dispatch thread runs.  */
static void
cmacs_gowl_clipboard_rearm (void)
{
  GowlSeat *seat;

  if (!cmacs_clipboard_watch_wanted || cmacs_gowl_compositor == NULL)
    return;
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat == NULL)
    return;
  if (cmacs_clipboard_handler_id == 0)
    cmacs_clipboard_handler_id =
      g_signal_connect (seat, "clipboard-changed",
                        G_CALLBACK (on_clipboard_changed), NULL);
  if (cmacs_clipboard_watch_primary && cmacs_psel_handler_id == 0)
    cmacs_psel_handler_id =
      g_signal_connect (seat, "primary-selection-changed",
                        G_CALLBACK (on_primary_selection_changed), NULL);
  else if (!cmacs_clipboard_watch_primary && cmacs_psel_handler_id != 0)
    {
      g_signal_handler_disconnect (seat, cmacs_psel_handler_id);
      cmacs_psel_handler_id = 0;
    }
}

DEFUN ("gowl-clipboard-watch", Fgowl_clipboard_watch,
       Sgowl_clipboard_watch, 0, 1, 0,
       doc: /* Start watching Wayland clipboard changes.
When a Wayland client copies text, it is pushed to the Emacs
kill-ring via `cmacs-gowl--on-clipboard-changed'.  A clipboard marked
transient (a password manager's copy) is not.

With PRIMARY non-nil the primary selection is pushed too -- every
mouse selection in any window, which is rarely what a kill ring is
for; Emacs's own selections are left out even then.

The watch is remembered: asked for before gowl runs, it starts with
`gowl-start', and it comes back after `gowl-stop' and `gowl-start'.
Returns t if the watch was connected now, nil if it already was (a
change of PRIMARY is applied either way) or gowl is not running.  */)
  (Lisp_Object primary)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  bool was;

  cmacs_clipboard_watch_wanted = true;
  cmacs_clipboard_watch_primary = !NILP (primary);
  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);
  was = cmacs_clipboard_handler_id != 0;
  cmacs_gowl_clipboard_rearm ();
  return unbind_to (lock_count,
                    !was && cmacs_clipboard_handler_id != 0 ? Qt : Qnil);
}

DEFUN ("gowl-clipboard-unwatch", Fgowl_clipboard_unwatch,
       Sgowl_clipboard_unwatch, 0, 0, 0,
       doc: /* Stop watching Wayland clipboard changes.
Also forgets the watch, so the next `gowl-start' does not bring it
back.  Returns t if watching was stopped, nil if not watching.  */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlSeat *seat;
  bool was = cmacs_clipboard_handler_id != 0;

  cmacs_clipboard_watch_wanted = false;
  cmacs_clipboard_watch_primary = false;
  if (cmacs_gowl_compositor == NULL || !was)
    return unbind_to (lock_count, Qnil);

  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    {
      g_signal_handler_disconnect (seat, cmacs_clipboard_handler_id);
      if (cmacs_psel_handler_id != 0)
        g_signal_handler_disconnect (seat, cmacs_psel_handler_id);
    }

  cmacs_clipboard_handler_id = 0;
  cmacs_psel_handler_id = 0;

  return unbind_to (lock_count, Qt);
}


/* ══════════════════════════════════════════════════════════════════════
 * Bar / Layer surface
 * ══════════════════════════════════════════════════════════════════════ */

/* ── Multi-bar helpers ─────────────────────────────────────────────
 *
 * The four DEFUNs below let Elisp inspect or change individual bar
 * slots (top / bottom).  POSITION is an optional symbol -- `top
 * (default), `bottom, or nil.
 *
 * Reads go through the bar provider's get_bar_insets vfunc, so
 * they always reflect the current state of the bar module.  Writes
 * go through gowl_module_manager_configure_all with a small
 * settings hash naming the slot via the "position" key, mirroring
 * what `(gowl-bar-configure '(("position" . "top") ...))' would do
 * from elisp -- this keeps a single source of truth for slot
 * dispatch in bar_configure().
 */

/* Translate an optional Lisp POSITION symbol to a "top"/"bottom"
   string.  Defaults to "top" if @position is nil or unrecognised. */
static const char *
bar_position_str (Lisp_Object position)
{
  if (EQ (position, intern ("bottom")))
    return "bottom";
  return "top";
}

/* Configure a single bar slot via the module manager.  Builds a
   one-shot settings hash with "position" + the named KEY = VALUE,
   then dispatches.  KEY/VALUE may be NULL to apply position alone
   (used by visibility wrappers that build the hash themselves). */
static void
bar_configure_slot (const char *position, const char *key, const char *value)
{
  GHashTable *inner, *outer;
  GowlModuleManager *mgr;

  /* Locked from the first question to the compositor; nothing here
     signals.  */
  cmacs_gowl_lock ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    {
      cmacs_gowl_unlock ();
      return;
    }

  inner = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (inner, (gpointer) "position", (gpointer) position);
  if (key != NULL && value != NULL)
    g_hash_table_insert (inner, (gpointer) key, (gpointer) value);
  outer = g_hash_table_new (g_str_hash, g_str_equal);
  g_hash_table_insert (outer, (gpointer) "bar", inner);

  gowl_module_manager_configure_all (mgr, outer);
  cmacs_gowl_unlock ();

  g_hash_table_unref (outer);
  g_hash_table_unref (inner);
}

DEFUN ("gowl-bar-height", Fgowl_bar_height,
       Sgowl_bar_height, 0, 1, 0,
       doc: /* Return the height in pixels of the bar at POSITION.
POSITION is `top' (default) or `bottom'.  Returns 0 if that slot
is not configured or has been hidden, or nil if the bar module
has no active provider. */)
  (Lisp_Object position)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  gint top = 0, bottom = 0;

  GOWL_CHECK_RUNNING ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return unbind_to (lock_count, Qnil);

  gowl_module_manager_get_bar_insets (mgr, NULL, &top, &bottom);
  if (EQ (position, intern ("bottom")))
    return unbind_to (lock_count, make_fixnum (bottom));
  return unbind_to (lock_count, make_fixnum (top));
}

DEFUN ("gowl-set-bar-height", Fgowl_set_bar_height,
       Sgowl_set_bar_height, 1, 2, 0,
       doc: /* Set the bar height to HEIGHT pixels.
Optional POSITION selects which slot (`top' default or `bottom'). */)
  (Lisp_Object height, Lisp_Object position)
{
  char buf[32];
  const char *pos;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNAT (height);
  pos = bar_position_str (position);
  snprintf (buf, sizeof (buf), "%"pI"d", XFIXNAT (height));
  bar_configure_slot (pos, "height", buf);
  return Qnil;
}

DEFUN ("gowl-bar-visible-p", Fgowl_bar_visible_p,
       Sgowl_bar_visible_p, 0, 1, 0,
       doc: /* Return non-nil if the bar at POSITION is visible.
POSITION is `top' (default) or `bottom'.  A slot is visible iff
its inset is greater than zero. */)
  (Lisp_Object position)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  gint top = 0, bottom = 0;
  gint v;

  GOWL_CHECK_RUNNING ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  if (mgr == NULL)
    return unbind_to (lock_count, Qnil);

  gowl_module_manager_get_bar_insets (mgr, NULL, &top, &bottom);
  v = EQ (position, intern ("bottom")) ? bottom : top;
  return unbind_to (lock_count, v > 0 ? Qt : Qnil);
}

DEFUN ("gowl-set-bar-visible", Fgowl_set_bar_visible,
       Sgowl_set_bar_visible, 1, 2, 0,
       doc: /* Set bar visibility.  Non-nil VISIBLE shows the bar.
Optional POSITION selects which slot (`top' default or `bottom').
Hiding releases the slot's surfaces but preserves its
configuration so a later show restores it. */)
  (Lisp_Object visible, Lisp_Object position)
{
  const char *pos;

  GOWL_CHECK_RUNNING ();
  pos = bar_position_str (position);
  bar_configure_slot (pos, "visible", NILP (visible) ? "false" : "true");
  return Qnil;
}


/* ══════════════════════════════════════════════════════════════════════
 * Input injection (text)
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-send-text", Fgowl_send_text, Sgowl_send_text, 1, 1, 0,
       doc: /* Send synthetic key events to type TEXT on the focused surface.
TEXT is a UTF-8 string.  Each character is mapped to a key of the
keyboard layout and injected as a press/release pair, with the
modifiers (Shift, AltGr) and the layout that produce it, and with
Caps Lock off; characters no key produces are skipped.  Signals an
error while the session is locked or a launcher or popup holds the
keyboard. */)
  (Lisp_Object text)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlSeat *seat;

  GOWL_CHECK_RUNNING ();
  CHECK_STRING (text);
  cmacs_gowl_check_input_allowed ("gowl-send-text");
  seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
  if (seat != NULL)
    gowl_seat_send_text (seat, SSDATA (text));
  return unbind_to (lock_count, Qnil);
}


/* ══════════════════════════════════════════════════════════════════════
 * Screenshots (client + region)
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-screenshot-client", Fgowl_screenshot_client,
       Sgowl_screenshot_client, 1, 1, 0,
       doc: /* Capture a screenshot of CLIENT.
Returns a list (WIDTH HEIGHT DATA) where DATA is a unibyte string
of RGBA pixel data, or nil on failure.  Signals `gowl-error' while
the session is locked: the window's own buffer is read, not the
screen, so the lock would not hide it. */)
  (Lisp_Object client)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  GError *err = NULL;
  GBytes *bytes;
  gint w, h;

  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);
  /* A capture of one window copies its buffer straight out of the
     surface, past the lock screen: while the person is away, an agent
     (or any MCP or eval caller) could read their mail by app id.
     gowl's own socket and its MCP module refuse the same. */
  if (gowl_compositor_is_locked (cmacs_gowl_compositor))
    xsignal1 (Qgowl_error,
              build_string ("Window capture is refused while the session "
                            "is locked"));

  bytes = gowl_compositor_screenshot_client (cmacs_gowl_compositor,
                                              c, &w, &h, &err);
  if (bytes == NULL)
    {
      if (err != NULL)
        {
          Lisp_Object msg = build_string (err->message);
          g_error_free (err);
          xsignal1 (Qgowl_error, msg);
        }
      return unbind_to (lock_count, Qnil);
    }

  {
    gsize size;
    const guint8 *data = g_bytes_get_data (bytes, &size);
    Lisp_Object str = make_unibyte_string ((const char *) data, size);
    g_bytes_unref (bytes);
    return unbind_to (lock_count, list3 (make_fixnum (w), make_fixnum (h), str));
  }
}

/* ══════════════════════════════════════════════════════════════════════
 * Staged windows (deps/gowl/src/core/gowl-stage.c, docs/stage.org)
 *
 * A staged window runs in this session on no screen: it keeps drawing,
 * can be captured and driven without touching the person's pointer or
 * focus, and is presented onto a monitor when it is ready.  Every DEFUN
 * here reaches the compositor and takes the gowl lock first.
 * ══════════════════════════════════════════════════════════════════════ */

/* A stage dimension argument: nil for "the default", else a fixnum. */
static gint
cmacs_gowl_stage_dim (Lisp_Object v)
{
  if (NILP (v))
    return 0;
  CHECK_FIXNAT (v);
  return (gint) XFIXNAT (v);
}

DEFUN ("gowl-stage-available-p", Fgowl_stage_available_p,
       Sgowl_stage_available_p, 0, 0, 0,
       doc: /* Return t when windows can be staged in this session.
A staged window runs on no screen; see `gowl-stage-client'. */)
  (void)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (count, Qnil);
  return unbind_to (count,
                    gowl_compositor_stage_available (cmacs_gowl_compositor)
                    ? Qt : Qnil);
}

DEFUN ("gowl-stage-spawn", Fgowl_stage_spawn, Sgowl_stage_spawn, 1, 3, 0,
       doc: /* Launch COMMAND with its first window staged; return its PID.
The window maps on no screen, never takes the focus, and can be driven
with `gowl-stage-pointer', `gowl-client-type-text' and
`gowl-client-send-key', captured with `gowl-screenshot-client', and
shown with `gowl-present-client'.  WIDTH and HEIGHT size the stage
\(64..4000); nil for 1280x800.  A dialog the program opens is staged
too.  A window the program hands to an already-running instance maps
under another pid and is not staged. */)
  (Lisp_Object command, Lisp_Object width, Lisp_Object height)
{
  specpdl_ref count;
  GError *err = NULL;
  GPid child_pid = 0;
  gint w, h;

  CHECK_STRING (command);
  w = cmacs_gowl_stage_dim (width);
  h = cmacs_gowl_stage_dim (height);
  count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  if (!gowl_compositor_stage_available (cmacs_gowl_compositor))
    xsignal1 (Qgowl_error,
              build_string ("staging is not available in this session"));

  /* The lock is held from the spawn to the registration, so the window
     cannot map in between: mapping happens on the dispatch thread,
     which needs this lock. */
  if (!cmacs_gowl_spawn_command (SSDATA (command), &child_pid, &err))
    cmacs_gowl_signal_gerror (err);
  gowl_compositor_stage_pid (cmacs_gowl_compositor, child_pid, w, h);
  return unbind_to (count, make_fixnum ((EMACS_INT) child_pid));
}

DEFUN ("gowl-stage-pid", Fgowl_stage_pid, Sgowl_stage_pid, 1, 4, 0,
       doc: /* Stage the next window PID (or a descendant of it) maps.
WIDTH and HEIGHT size the stage; nil for the default.  For a program
started some other way than `gowl-stage-spawn'.

With EVERY non-nil, stage every window PID maps, not only the first --
for a program moved in from another compositor, whose windows all map
at once -- until one of them is presented, the process PID exits, or
`gowl-stage-forget-pid' takes it back.  Its last staged window unmapping
while the process carries on (a splash, a hidden toplevel) does not end
it. */)
  (Lisp_Object pid, Lisp_Object width, Lisp_Object height,
   Lisp_Object every)
{
  specpdl_ref count;
  gint w, h;

  CHECK_FIXNAT (pid);
  w = cmacs_gowl_stage_dim (width);
  h = cmacs_gowl_stage_dim (height);
  count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  gowl_compositor_stage_pid_full (cmacs_gowl_compositor,
                                  (pid_t) XFIXNAT (pid), w, h,
                                  !NILP (every));
  return unbind_to (count, Qt);
}

DEFUN ("gowl-stage-forget-pid", Fgowl_stage_forget_pid,
       Sgowl_stage_forget_pid, 1, 1, 0,
       doc: /* Take back what `gowl-stage-pid' asked for PID.
Windows PID maps from now on are shown as usual; windows already staged
stay staged.  Return t when there was something to take back. */)
  (Lisp_Object pid)
{
  specpdl_ref count;
  gboolean removed;

  CHECK_FIXNAT (pid);
  count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  removed = gowl_compositor_forget_stage_pid (cmacs_gowl_compositor,
                                              (pid_t) XFIXNAT (pid));
  return unbind_to (count, removed ? Qt : Qnil);
}

DEFUN ("gowl-stage-client", Fgowl_stage_client, Sgowl_stage_client, 1, 3, 0,
       doc: /* Take CLIENT off the screen and onto a stage of its own.
It keeps running and drawing and can be captured and driven, but no
monitor shows it; its tile closes and its focus passes on.  WIDTH and
HEIGHT size the stage; nil keeps the window's size.  Signals
`gowl-error' for an embedded, overlay or already staged window. */)
  (Lisp_Object client, Lisp_Object width, Lisp_Object height)
{
  specpdl_ref count;
  GError *err = NULL;
  GowlClient *c;
  gint w, h;

  w = cmacs_gowl_stage_dim (width);
  h = cmacs_gowl_stage_dim (height);
  count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);
  if (!gowl_compositor_stage_client (cmacs_gowl_compositor, c, w, h, &err))
    cmacs_gowl_signal_gerror (err);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-present-client", Fgowl_present_client, Sgowl_present_client,
       1, 2, 0,
       doc: /* Put staged CLIENT on MONITOR's current tags and focus it.
MONITOR nil means the focused output.  The focus is not taken while a
launcher, a popup or the lock screen holds the keyboard.  Return t, or
nil when CLIENT was not staged. */)
  (Lisp_Object client, Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  GowlMonitor *m = NULL;

  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);
  if (!NILP (monitor))
    m = gowl_resolve_monitor (monitor);
  return unbind_to (count,
                    gowl_compositor_present_client (cmacs_gowl_compositor,
                                                    c, m)
                    ? Qt : Qnil);
}

DEFUN ("gowl-staged-clients", Fgowl_staged_clients, Sgowl_staged_clients,
       0, 0, 0,
       doc: /* Return the staged clients, oldest first. */)
  (void)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  Lisp_Object result = Qnil;
  GList *staged, *l;

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (count, Qnil);
  staged = gowl_compositor_get_staged_clients (cmacs_gowl_compositor);
  for (l = g_list_last (staged); l != NULL; l = l->prev)
    result = Fcons (cmacs_gobject_wrap (G_OBJECT (l->data)), result);
  g_list_free (staged);
  return unbind_to (count, result);
}

DEFUN ("gowl-client-staged-p", Fgowl_client_staged_p, Sgowl_client_staged_p,
       1, 1, 0,
       doc: /* Return t when CLIENT is on a stage. */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();

  GOWL_CHECK_RUNNING ();
  return unbind_to (count,
                    gowl_compositor_client_is_staged (
                      cmacs_gowl_compositor, gowl_resolve_client (client))
                    ? Qt : Qnil);
}

DEFUN ("gowl-stage-info", Fgowl_stage_info, Sgowl_stage_info, 1, 1, 0,
       doc: /* Return staged CLIENT's stage as a plist, or nil.
The plist is (:width W :height H :ready READY :note NOTE): READY is t
once the program driving it called `gowl-stage-ready', NOTE is the
sentence it gave, or nil. */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  const gchar *note = NULL;
  gboolean ready = FALSE;
  gint w = 0, h = 0;

  GOWL_CHECK_RUNNING ();
  if (!gowl_compositor_get_stage_info (cmacs_gowl_compositor,
                                       gowl_resolve_client (client),
                                       &w, &h, &ready, &note))
    return unbind_to (count, Qnil);
  return unbind_to (count,
                    list (QCwidth, make_fixnum (w),
                          QCheight, make_fixnum (h),
                          intern_c_string (":ready"), ready ? Qt : Qnil,
                          intern_c_string (":note"),
                          note != NULL ? build_string (note) : Qnil));
}

DEFUN ("gowl-stage-resize", Fgowl_stage_resize, Sgowl_stage_resize, 3, 3, 0,
       doc: /* Resize staged CLIENT, and its stage, to WIDTH x HEIGHT. */)
  (Lisp_Object client, Lisp_Object width, Lisp_Object height)
{
  specpdl_ref count;
  gint w, h;

  CHECK_FIXNAT (width);
  CHECK_FIXNAT (height);
  w = (gint) XFIXNAT (width);
  h = (gint) XFIXNAT (height);
  count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  return unbind_to (count,
                    gowl_compositor_resize_staged (cmacs_gowl_compositor,
                                                   gowl_resolve_client (client),
                                                   w, h)
                    ? Qt : Qnil);
}

DEFUN ("gowl-stage-ready", Fgowl_stage_ready, Sgowl_stage_ready, 1, 2, 0,
       doc: /* Say staged CLIENT is ready to be shown, with NOTE.
Nothing moves.  The compositor's \"stage-changed\" signal fires with
\"ready\" (see `cmacs-gowl-stage-changed-functions'), and whoever shows
notifications offers to present it. */)
  (Lisp_Object client, Lisp_Object note)
{
  specpdl_ref count;

  if (!NILP (note))
    CHECK_STRING (note);
  count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  return unbind_to (count,
                    gowl_compositor_stage_ready (cmacs_gowl_compositor,
                                                 gowl_resolve_client (client),
                                                 NILP (note) ? NULL
                                                 : SSDATA (note))
                    ? Qt : Qnil);
}

/* Free a GArray from the specpdl. */
static void
cmacs_gowl_free_garray (void *array)
{
  g_array_unref ((GArray *) array);
}

/* One element of `gowl-stage-pointer''s STEPS into EVENTS; signals on
   a malformed step. */
static void
cmacs_gowl_stage_step (Lisp_Object step, GArray *events)
{
  GowlStagePointerEvent ev;
  Lisp_Object type, x, y, button, count_obj, dx, dy;
  guint32 code = BTN_LEFT;
  EMACS_INT n, i;

  if (!CONSP (step))
    error ("gowl-stage-pointer: each step is a plist, not %s",
           SDATA (Fprin1_to_string (step, Qnil, Qnil)));
  type = plist_get (step, QCtype);
  x = plist_get (step, intern_c_string (":x"));
  y = plist_get (step, intern_c_string (":y"));
  button = plist_get (step, QCbutton);
  count_obj = plist_get (step, intern_c_string (":count"));
  dx = plist_get (step, intern_c_string (":dx"));
  dy = plist_get (step, intern_c_string (":dy"));

  memset (&ev, 0, sizeof ev);
  if (!NILP (button))
    {
      if (EQ (button, intern_c_string ("right")))
        code = BTN_RIGHT;
      else if (EQ (button, intern_c_string ("middle")))
        code = BTN_MIDDLE;
      else if (!EQ (button, intern_c_string ("left")))
        error ("gowl-stage-pointer: :button is left, right or middle");
    }

  /* A step naming a point moves there first. */
  if (NUMBERP (x) && NUMBERP (y))
    {
      ev.kind = GOWL_STAGE_POINTER_MOTION;
      ev.x = XFLOATINT (x);
      ev.y = XFLOATINT (y);
      g_array_append_val (events, ev);
    }

  if (EQ (type, intern_c_string ("move")))
    {
      if (!(NUMBERP (x) && NUMBERP (y)))
        error ("gowl-stage-pointer: a move needs :x and :y");
    }
  else if (EQ (type, intern_c_string ("down"))
           || EQ (type, intern_c_string ("up"))
           || EQ (type, intern_c_string ("click")))
    {
      gboolean down = !EQ (type, intern_c_string ("up"));
      gboolean up = !EQ (type, intern_c_string ("down"));

      n = FIXNUMP (count_obj) ? XFIXNUM (count_obj) : 1;
      n = n < 1 ? 1 : n > 3 ? 3 : n;
      ev.kind = GOWL_STAGE_POINTER_BUTTON;
      ev.button = code;
      for (i = 0; i < n; i++)
        {
          if (down)
            {
              ev.pressed = TRUE;
              g_array_append_val (events, ev);
            }
          if (up)
            {
              ev.pressed = FALSE;
              g_array_append_val (events, ev);
            }
        }
    }
  else if (EQ (type, intern_c_string ("scroll")))
    {
      double sdx = NUMBERP (dx) ? XFLOATINT (dx) : 0.0;
      double sdy = NUMBERP (dy) ? XFLOATINT (dy) : 0.0;

      ev.kind = GOWL_STAGE_POINTER_AXIS;
      if (sdy != 0.0)
        {
          ev.horizontal = FALSE;
          ev.value = sdy * 15.0;
          ev.value120 = (gint32) (sdy * 120.0);
          g_array_append_val (events, ev);
        }
      if (sdx != 0.0)
        {
          ev.horizontal = TRUE;
          ev.value = sdx * 15.0;
          ev.value120 = (gint32) (sdx * 120.0);
          g_array_append_val (events, ev);
        }
    }
  else
    error ("gowl-stage-pointer: :type is move, down, up, click or scroll");
}

DEFUN ("gowl-stage-pointer", Fgowl_stage_pointer, Sgowl_stage_pointer,
       2, 2, 0,
       doc: /* Play pointer STEPS into staged CLIENT as one gesture.
STEPS is a list of plists, in window pixels (0,0 is the top-left of
what `gowl-screenshot-client' shows):

  (:type move :x X :y Y)
  (:type click :x X :y Y :button left :count 2)   ; :button right/middle
  (:type down :x X :y Y) (:type up)
  (:type scroll :x X :y Y :dy 3 :dx 0)            ; wheel notches

All of one call happen inside one pointer focus, so a down, some moves
and an up in one call are a drag the program sees whole.  The real
cursor does not move and the seat's pointer goes back where it was.
Return t, or nil when it could not be delivered (not staged, locked). */)
  (Lisp_Object client, Lisp_Object steps)
{
  specpdl_ref count = SPECPDL_INDEX ();
  GArray *events;
  GowlClient *c;
  Lisp_Object tail;
  gboolean ok;

  CHECK_LIST (steps);
  /* Freed through the specpdl: a malformed step signals, and `error'
     longjmps past any cleanup written after it. */
  events = g_array_new (FALSE, TRUE, sizeof (GowlStagePointerEvent));
  record_unwind_protect_ptr (cmacs_gowl_free_garray, events);
  /* Parse before the lock: nothing of the compositor's is touched
     until every step has been read. */
  for (tail = steps; CONSP (tail); tail = XCDR (tail))
    cmacs_gowl_stage_step (XCAR (tail), events);
  if (events->len == 0 || events->len > 1024)
    error ("gowl-stage-pointer: 1..1024 events, not %u", events->len);

  cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);
  ok = gowl_compositor_stage_pointer (cmacs_gowl_compositor, c,
                                      (const GowlStagePointerEvent *)
                                      (gpointer) events->data,
                                      events->len);
  if (ok)
    wl_display_flush_clients (gowl_compositor_get_wl_display (
                                cmacs_gowl_compositor));
  return unbind_to (count, ok ? Qt : Qnil);
}

DEFUN ("gowl-client-type-text", Fgowl_client_type_text,
       Sgowl_client_type_text, 2, 2, 0,
       doc: /* Type TEXT into CLIENT, staged or not, without moving focus.
The seat's keyboard focus is lent to CLIENT for the length of the text
and handed back with the real keyboard's held keys and modifiers.
Return the number of characters typed, or nil when refused (locked, or
a launcher or popup holds the keyboard). */)
  (Lisp_Object client, Lisp_Object text)
{
  specpdl_ref count;
  gint sent;

  CHECK_STRING (text);
  count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  sent = gowl_compositor_send_text_to_client (cmacs_gowl_compositor,
                                              gowl_resolve_client (client),
                                              SSDATA (text));
  wl_display_flush_clients (gowl_compositor_get_wl_display (
                              cmacs_gowl_compositor));
  return unbind_to (count, sent < 0 ? Qnil : make_fixnum (sent));
}

DEFUN ("gowl-client-send-key", Fgowl_client_send_key, Sgowl_client_send_key,
       2, 2, 0,
       doc: /* Send the chord KEY ("Ctrl+c", "Return") to CLIENT.
Like `gowl-client-type-text', the focus is lent and given back.
Return t, or nil when it could not be delivered. */)
  (Lisp_Object client, Lisp_Object key)
{
  specpdl_ref count;
  guint mods = 0, sym = 0;
  guint32 code;
  gboolean shift = FALSE, ok;

  CHECK_STRING (key);
  if (!gowl_keybind_parse (SSDATA (key), &mods, &sym))
    error ("gowl-client-send-key: cannot read %s (write Ctrl+c, Return ...)",
           SDATA (key));
  count = cmacs_gowl_lock_scoped ();
  GOWL_CHECK_RUNNING ();
  code = gowl_compositor_keysym_to_keycode (cmacs_gowl_compositor, sym,
                                            &shift);
  if (code == 0)
    xsignal1 (Qgowl_error,
              CALLN (Fformat, build_string ("no key in the keymap types %s"),
                     key));
  if (shift)
    mods |= WLR_MODIFIER_SHIFT;
  ok = gowl_compositor_send_key_to_client (cmacs_gowl_compositor,
                                           gowl_resolve_client (client),
                                           code, mods);
  wl_display_flush_clients (gowl_compositor_get_wl_display (
                              cmacs_gowl_compositor));
  return unbind_to (count, ok ? Qt : Qnil);
}

DEFUN ("gowl-screenshot-region", Fgowl_screenshot_region,
       Sgowl_screenshot_region, 4, 5, 0,
       doc: /* Capture a region of the desktop.
X, Y, W, H define the rectangle in LAYOUT coordinates -- the same ones
`gowl-list-monitors' and a client's geometry are in.  MONITOR is a
GowlMonitor object naming the output to read, or nil to use the one the
rectangle starts on.

Returns a list (WIDTH HEIGHT DATA) of RGBA pixel data.  WIDTH and HEIGHT
are in DEVICE pixels, so on a scaled output they are larger than W and H:
a 400x300 region at scale 2 comes back 800x600.  Use the returned values
rather than the ones passed in. */)
  (Lisp_Object x, Lisp_Object y, Lisp_Object w, Lisp_Object h,
   Lisp_Object monitor)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GError *err = NULL;
  GBytes *bytes;
  gint out_w = 0, out_h = 0;
  const gchar *name = NULL;

  GOWL_CHECK_RUNNING ();
  CHECK_FIXNUM (x);
  CHECK_FIXNUM (y);
  CHECK_FIXNUM (w);
  CHECK_FIXNUM (h);

  if (!NILP (monitor))
    {
      GowlMonitor *mon = gowl_resolve_monitor (monitor);
      struct wlr_output *output = gowl_monitor_get_wlr_output (mon);
      if (output != NULL)
        name = output->name;
    }

  /* The crop used to be open-coded here, against an image in device
     pixels using coordinates in layout units -- so on a scaled output
     it returned a picture of somewhere else.  gowl does the conversion
     now; there is no second copy of that arithmetic to get wrong.  */
  bytes = gowl_compositor_screenshot_region (cmacs_gowl_compositor, name,
                                             (gint) XFIXNUM (x),
                                             (gint) XFIXNUM (y),
                                             (gint) XFIXNUM (w),
                                             (gint) XFIXNUM (h),
                                             &out_w, &out_h, &err);
  if (bytes == NULL)
    {
      if (err != NULL)
        {
          Lisp_Object msg = build_string (err->message);
          g_error_free (err);
          xsignal1 (Qgowl_error, msg);
        }
      return unbind_to (lock_count, Qnil);
    }

  {
    gsize size;
    const guint8 *src = g_bytes_get_data (bytes, &size);
    Lisp_Object str = make_uninit_string (size);

    memcpy (SDATA (str), src, size);
    STRING_SET_UNIBYTE (str);
    g_bytes_unref (bytes);
    return unbind_to (lock_count, list3 (make_fixnum (out_w), make_fixnum (out_h), str));
  }
}


/* ══════════════════════════════════════════════════════════════════════
 * Screenshot & Recording (high-level)
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-screenshot", Fgowl_screenshot, Sgowl_screenshot, 0, 3, 0,
       doc: /* Take a screenshot and save as PNG.
Optional MODE is a symbol: `desktop' (default), `window', or `all'.
Optional PATH is the output file; nil uses ~/Pictures/Screenshots/.
Optional NO-CLIPBOARD non-nil skips clipboard copy.
Returns the saved file path as a string.  `window' signals while the
session is locked (it reads the window, not the lock screen). */)
  (Lisp_Object mode, Lisp_Object path, Lisp_Object no_clipboard)
{
  GBytes *data = NULL;
  gint w = 0, h = 0;
  GError *err = NULL;
  g_autofree gchar *save_path = NULL;
  g_autofree gchar *dir = NULL;

  GOWL_CHECK_RUNNING ();

  /* MODE defaults to 'desktop when nil */
  if (NILP (mode))
    mode = intern_c_string ("desktop");
  else
    CHECK_SYMBOL (mode);

  /* Capture based on mode */
  if (EQ (mode, intern_c_string ("desktop")))
    {
      cmacs_gowl_lock ();
      data = gowl_compositor_screenshot_output (cmacs_gowl_compositor,
                                                 NULL, &w, &h, &err);
      cmacs_gowl_unlock ();
    }
  else if (EQ (mode, intern_c_string ("window")))
    {
      GowlClient *focused;

      gboolean locked;

      cmacs_gowl_lock ();
      /* Not behind the lock screen: this reads the window's buffer,
         not what the screen shows (see `gowl-screenshot-client').  */
      locked = gowl_compositor_is_locked (cmacs_gowl_compositor);
      focused = locked ? NULL
        : gowl_compositor_get_focused_client (cmacs_gowl_compositor);
      if (focused != NULL)
        data = gowl_compositor_screenshot_client (cmacs_gowl_compositor,
                                                   focused, &w, &h, &err);
      cmacs_gowl_unlock ();
      if (locked)
        xsignal1 (Qgowl_error,
                  build_string ("Window capture is refused while the "
                                "session is locked"));
    }
  else if (EQ (mode, intern_c_string ("all")))
    {
      cmacs_gowl_lock ();
      data = gowl_compositor_screenshot_all (cmacs_gowl_compositor,
                                              &w, &h, &err);
      cmacs_gowl_unlock ();
    }
  else
    {
      xsignal1 (Qgowl_error,
                 build_string ("Unknown mode: use desktop, window, or all"));
    }

  if (data == NULL)
    {
      if (err != NULL)
        {
          Lisp_Object msg = build_string (err->message);
          g_error_free (err);
          xsignal1 (Qgowl_error, msg);
        }
      return Qnil;
    }

  /* Determine save path */
  if (STRINGP (path))
    {
      save_path = g_strdup (SSDATA (path));
      dir = g_path_get_dirname (save_path);
      g_mkdir_with_parents (dir, 0755);
    }
  else
    {
      char timebuf[64];
      time_t t = time (NULL);
      struct tm tm;
      const char *home = getenv ("HOME");

      localtime_r (&t, &tm);
      strftime (timebuf, sizeof (timebuf),
                "screenshot_%Y%m%d_%H%M%S", &tm);

      dir = g_strdup_printf ("%s/Pictures/Screenshots",
                             home ? home : "/tmp");
      g_mkdir_with_parents (dir, 0755);
      save_path = g_strdup_printf ("%s/%s.png", dir, timebuf);
    }

  /* Save PNG */
  if (!gowl_compositor_save_png (data, w, h, save_path, &err))
    {
      g_bytes_unref (data);
      if (err != NULL)
        {
          Lisp_Object msg = build_string (err->message);
          g_error_free (err);
          xsignal1 (Qgowl_error, msg);
        }
      return Qnil;
    }

  g_bytes_unref (data);

  /* The picture on the clipboard, from the file just written: one
     encode is enough, and its bytes are what a paste should give.  The
     compositor feeds the reader from its own event loop, so nothing
     waits here.  A failure costs the copy, not the screenshot.  */
  if (NILP (no_clipboard))
    {
      gchar *png = NULL;
      gsize len = 0;

      if (g_file_get_contents (save_path, &png, &len, NULL) && len > 0)
        {
          GBytes *bytes = g_bytes_new_take (g_steal_pointer (&png), len);
          GowlSeat *seat;

          cmacs_gowl_lock ();
          seat = gowl_compositor_get_seat (cmacs_gowl_compositor);
          if (seat != NULL)
            gowl_seat_set_clipboard_bytes (seat, bytes, "image/png");
          cmacs_gowl_unlock ();
          g_bytes_unref (bytes);
        }
      g_free (png);
    }

  return build_string (save_path);
}

DEFUN ("gowl-screenshot-save-png", Fgowl_screenshot_save_png,
       Sgowl_screenshot_save_png, 4, 4, 0,
       doc: /* Save RGBA pixel DATA as a PNG file.
WIDTH and HEIGHT are dimensions.  DATA is a unibyte string of RGBA
pixel data.  PATH is the output file path.
Returns t on success. */)
  (Lisp_Object width, Lisp_Object height, Lisp_Object data,
   Lisp_Object path)
{
  GBytes *bytes;
  GError *err = NULL;
  g_autofree gchar *dir = NULL;

  CHECK_FIXNAT (width);
  CHECK_FIXNAT (height);
  CHECK_STRING (data);
  CHECK_STRING (path);

  /* The PNG writer copies WIDTH * 4 bytes for each of HEIGHT rows out
     of DATA: a zero HEIGHT divided by zero there, and dimensions DATA
     does not cover read past the string.  Refuse both here, before
     anything is created (gowl_compositor_save_png checks again for
     its other callers).  */
  if (XFIXNAT (width) == 0 || XFIXNAT (height) == 0
      || XFIXNAT (width) > 32767 || XFIXNAT (height) > 32767
      || (EMACS_UINT) SBYTES (data)
         < (EMACS_UINT) XFIXNAT (width) * 4 * (EMACS_UINT) XFIXNAT (height))
    xsignal2 (Qargs_out_of_range, Fcons (width, height),
              make_fixnum (SBYTES (data)));

  bytes = g_bytes_new_static (SDATA (data), SBYTES (data));

  dir = g_path_get_dirname (SSDATA (path));
  g_mkdir_with_parents (dir, 0755);

  if (!gowl_compositor_save_png (bytes,
                                  (gint) XFIXNAT (width),
                                  (gint) XFIXNAT (height),
                                  SSDATA (path), &err))
    {
      g_bytes_unref (bytes);
      if (err != NULL)
        {
          Lisp_Object msg = build_string (err->message);
          g_error_free (err);
          xsignal1 (Qgowl_error, msg);
        }
      return Qnil;
    }

  g_bytes_unref (bytes);
  return Qt;
}

DEFUN ("gowl-screenshot-all", Fgowl_screenshot_all,
       Sgowl_screenshot_all, 0, 0, 0,
       doc: /* Capture all monitors stitched together.
Returns a list (WIDTH HEIGHT DATA) where DATA is a unibyte string
of RGBA pixel data, or nil on failure. */)
  (void)
{
  GError *err = NULL;
  GBytes *bytes;
  gint w, h;

  GOWL_CHECK_RUNNING ();

  cmacs_gowl_lock ();
  bytes = gowl_compositor_screenshot_all (cmacs_gowl_compositor,
                                           &w, &h, &err);
  cmacs_gowl_unlock ();

  if (bytes == NULL)
    {
      if (err != NULL)
        {
          Lisp_Object msg = build_string (err->message);
          g_error_free (err);
          xsignal1 (Qgowl_error, msg);
        }
      return Qnil;
    }

  {
    gsize size;
    const guint8 *data = g_bytes_get_data (bytes, &size);
    Lisp_Object str = make_unibyte_string ((const char *) data, size);
    g_bytes_unref (bytes);
    return list3 (make_fixnum (w), make_fixnum (h), str);
  }
}

/* ── Screen recording finished ───────────────────────────────────────
 *
 * The recording provider emits `recording-finished' on the COMPOSITOR
 * thread once the encoder is reaped: after `gowl-record-stop' (which
 * finalizes later, without waiting) and after a recording that ended
 * by itself.  No Lisp may run there.  The handler copies the four
 * values into C memory and queues them to Emacs's thread, where
 * `gowl-recording-finished-functions' runs with a plist.  */

struct cmacs_gowl_recording_done
{
  gchar *path;
  gboolean success;
  gint status;
  guint64 frames_dropped;
};

#define CMACS_GOWL_RECORDING_WATCHED_KEY "cmacs-gowl-recording-watched"

static void
cmacs_gowl_recording_done_free (gpointer data)
{
  struct cmacs_gowl_recording_done *done = data;

  g_free (done->path);
  g_free (done);
}

/* One hook function, isolated: the dispatcher's guarded call reports an
   error or a throw (in *Messages*) and swallows it, and the nil answer keeps
   run_hook_with_args going to the next function.  The hook used to be
   run with a single safe_calln of `run-hook-with-args', which stops at
   the first error -- so a user function that signalled, added after
   `cmacs-gowl-record-stop-and-wait' installed its catcher (add-hook
   prepends), kept the catcher from ever running and the wait spun out
   its whole timeout.  The same per-function isolation the signal
   bridges get from `cmacs-gowl--run-hook-isolated'.  */
static Lisp_Object
cmacs_gowl_recording_hook_funcall (ptrdiff_t nargs, Lisp_Object *args)
{
  cmacs_dispatch_safe_callN (args[0], nargs - 1, args + 1);
  return Qnil;
}

/* On Emacs's thread: run the hook with the plist, each function on its
   own (above).  */
static gboolean
cmacs_gowl_recording_done_idle (gpointer data)
{
  struct cmacs_gowl_recording_done *done = data;
  Lisp_Object plist;

  plist = list4 (intern_c_string (":path"),
                 done->path != NULL ? build_string (done->path) : Qnil,
                 intern_c_string (":success"), done->success ? Qt : Qnil);
  plist = nconc2 (plist,
                  list4 (intern_c_string (":status"), make_fixnum (done->status),
                         intern_c_string (":frames-dropped"),
                         make_uint (done->frames_dropped)));
  {
    Lisp_Object hook_args[2];

    hook_args[0] = Qgowl_recording_finished_functions;
    hook_args[1] = plist;
    run_hook_with_args (2, hook_args, cmacs_gowl_recording_hook_funcall);
  }
  return G_SOURCE_REMOVE;
}

/* `recording-finished', on the compositor thread: copy, queue,
   return.  */
static void
cmacs_gowl_on_recording_finished (GObject *provider, const gchar *path,
                                  gboolean success, gint status,
                                  guint64 frames_dropped, gpointer data)
{
  struct cmacs_gowl_recording_done *done;

  (void) provider;
  (void) data;

  done = g_new0 (struct cmacs_gowl_recording_done, 1);
  done->path = g_strdup (path);
  done->success = success;
  done->status = status;
  done->frames_dropped = frames_dropped;
  cmacs_glib_invoke_on_main (cmacs_gowl_recording_done_idle, done,
                             cmacs_gowl_recording_done_free);
}

/* Connect the handler to the recording module MOD once.  The record is
   object data on MOD itself, so it lives and dies with that module
   instance: a module reloaded, or the next compositor's, is a new
   object and gets its own connection, and no stale pointer can make it
   skip one.  Call under the gowl lock.  */
static void
cmacs_gowl_recording_watch (GowlModule *mod)
{
  if (mod == NULL || !GOWL_IS_RECORDING_PROVIDER (mod)
      || g_object_get_data (G_OBJECT (mod),
                            CMACS_GOWL_RECORDING_WATCHED_KEY) != NULL)
    return;
  g_signal_connect (mod, "recording-finished",
                    G_CALLBACK (cmacs_gowl_on_recording_finished), NULL);
  g_object_set_data (G_OBJECT (mod), CMACS_GOWL_RECORDING_WATCHED_KEY,
                     GINT_TO_POINTER (1));
}

DEFUN ("gowl-record-start", Fgowl_record_start, Sgowl_record_start,
       0, 2, 0,
       doc: /* Start screen recording.
Optional MODE is a symbol: `desktop' (default), `window', or `all'.
`desktop' records the output focused when the recording starts (it
does not follow focus); `window' records the focused window, and is
refused while the session is locked.
Optional PATH is the output file; nil uses ~/Videos/Recordings/.
Returns the output file path.
Signals `gowl-error' if ffmpeg is not found or a recording is active. */)
  (Lisp_Object mode, Lisp_Object path)
{
  specpdl_ref lock_count;
  GowlModuleManager *mgr;
  GowlModule *mod;
  GError *err = NULL;
  GowlCaptureMode capture_mode;
  gchar *save_path;
  gboolean ok;
  Lisp_Object result;

  GOWL_CHECK_RUNNING ();

  /* MODE defaults to 'desktop when nil */
  if (NILP (mode))
    mode = intern_c_string ("desktop");
  else
    CHECK_SYMBOL (mode);

  /* Map mode symbol to enum */
  if (EQ (mode, intern_c_string ("desktop")))
    capture_mode = GOWL_CAPTURE_MODE_DESKTOP;
  else if (EQ (mode, intern_c_string ("window")))
    capture_mode = GOWL_CAPTURE_MODE_WINDOW;
  else if (EQ (mode, intern_c_string ("all")))
    capture_mode = GOWL_CAPTURE_MODE_ALL;
  else
    xsignal1 (Qgowl_error,
              build_string ("Unknown mode: use desktop, window, or all"));

  /* Is there a recorder at all?  Asked under the lock (the module set
     is the dispatch thread's too), and asked before any directory is
     made for a recording that cannot happen.  The specpdl releases the
     lock if this signals.  Only this thread loads and unloads modules,
     so the module stays put across the short unlocked stretch
     below.  */
  lock_count = cmacs_gowl_lock_scoped ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  mod = mgr != NULL ? gowl_module_manager_find_module (mgr, "recording") : NULL;
  if (mod == NULL || !GOWL_IS_RECORDING_PROVIDER (mod))
    xsignal1 (Qgowl_error,
              build_string ("Recording module not loaded"));
  cmacs_gowl_recording_watch (mod);
  unbind_to (lock_count, Qnil);

  /* Determine save path -- with the lock released, since making the
     directory is file system work.  Plain g_malloc'd strings, freed by
     hand: every exit below may signal, and a longjmp runs no g_auto
     cleanup.  */
  if (STRINGP (path))
    {
      save_path = g_strdup (SSDATA (path));
    }
  else
    {
      char timebuf[64];
      time_t t = time (NULL);
      struct tm tm;
      const char *home = getenv ("HOME");
      gchar *dir;

      localtime_r (&t, &tm);
      strftime (timebuf, sizeof (timebuf),
                "recording_%Y%m%d_%H%M%S", &tm);

      dir = g_strdup_printf ("%s/Videos/Recordings",
                             home ? home : "/tmp");
      g_mkdir_with_parents (dir, 0755);
      save_path = g_strdup_printf ("%s/%s.mp4", dir, timebuf);
      g_free (dir);
    }

  lock_count = cmacs_gowl_lock_scoped ();
  /* `window' records the focused window.  It used to pass no window at
     all, and the recorder refuses window mode without one, so the
     documented mode could only signal.  Not while locked: the focused
     window is then the one the lock screen hides (the screenshot
     DEFUNs refuse the same).  */
  {
    GowlClient *target = NULL;

    if (capture_mode == GOWL_CAPTURE_MODE_WINDOW)
      {
        if (gowl_compositor_is_locked (cmacs_gowl_compositor))
          {
            g_free (save_path);
            xsignal1 (Qgowl_error, build_string ("The session is locked"));
          }
        target = gowl_compositor_get_focused_client (cmacs_gowl_compositor);
        if (target == NULL)
          {
            g_free (save_path);
            xsignal1 (Qgowl_error,
                      build_string ("No focused window to record"));
          }
      }
    ok = gowl_recording_provider_start (
             GOWL_RECORDING_PROVIDER (mod),
             capture_mode, NULL, (GObject *) target,
             0, 0, 0, 0,
             save_path, &err);
  }

  if (!ok)
    {
      g_free (save_path);
      if (err != NULL)
        cmacs_gowl_signal_gerror (err);
      return unbind_to (lock_count, Qnil);
    }

  result = build_string (save_path);
  g_free (save_path);
  return unbind_to (lock_count, result);
}

DEFUN ("gowl-record-stop", Fgowl_record_stop, Sgowl_record_stop,
       0, 0, 0,
       doc: /* Stop the current screen recording.
Returns the output file path at once, or nil if not recording.

The file is NOT necessarily complete yet: the encoder is still
draining (ordinarily a moment, up to about 13 seconds for one that has
stalled), and nothing here waits for it.  When it has finished,
`gowl-recording-finished-functions' runs with a plist
\(:path PATH :success SUCCESS :status STATUS :frames-dropped N).
`cmacs-gowl-record-stop-and-wait' waits for that, for a caller that
needs the finished file.  */)
  (void)
{
  specpdl_ref lock_count;
  GowlModuleManager *mgr;
  GowlModule *mod;
  GError *err = NULL;
  gchar *out_path = NULL;
  Lisp_Object result = Qnil;

  GOWL_CHECK_RUNNING ();

  /* Lookup and the fast cleanup (disconnect signal, close pipe) under
     the lock, taken before the first question to the compositor.  */
  lock_count = cmacs_gowl_lock_scoped ();
  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  mod = mgr != NULL ? gowl_module_manager_find_module (mgr, "recording") : NULL;
  if (mod == NULL || !GOWL_IS_RECORDING_PROVIDER (mod))
    return unbind_to (lock_count, Qnil);

  /* Stop (disconnect, close the pipe), then hand the encoder to the
     provider to reap on the compositor's event loop: nothing here
     waits for ffmpeg, which can take up to ~13 s to drain.  When it
     has been reaped the provider emits `recording-finished', and
     `gowl-recording-finished-functions' runs on this thread with the
     finished file (cmacs_gowl_recording_watch).  Watched before the
     stop, so a recording started from a key or the bar is covered.  */
  cmacs_gowl_recording_watch (mod);
  gowl_recording_provider_stop (GOWL_RECORDING_PROVIDER (mod),
                                 &out_path, &err);
  gowl_recording_provider_finalize_later (GOWL_RECORDING_PROVIDER (mod));
  unbind_to (lock_count, Qnil);

  /* Strings copied and freed before any signal: a longjmp runs no
     g_auto cleanup.  */
  if (err != NULL)
    {
      g_free (out_path);
      cmacs_gowl_signal_gerror (err);
    }

  if (out_path != NULL)
    {
      result = build_string (out_path);
      g_free (out_path);
    }
  return result;
}

DEFUN ("gowl-recording-p", Fgowl_recording_p, Sgowl_recording_p,
       0, 0, 0,
       doc: /* Return non-nil if a screen recording is in progress. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlModuleManager *mgr;
  GowlModule *mod;

  GOWL_CHECK_RUNNING ();

  mgr = gowl_compositor_get_module_manager (cmacs_gowl_compositor);
  mod = gowl_module_manager_find_module (mgr, "recording");
  if (mod == NULL || !GOWL_IS_RECORDING_PROVIDER (mod))
    return unbind_to (lock_count, Qnil);

  return unbind_to (lock_count, gowl_recording_provider_is_recording (
             GOWL_RECORDING_PROVIDER (mod)) ? Qt : Qnil);
}


/* ══════════════════════════════════════════════════════════════════════
 * Layer surfaces
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-list-layer-surfaces", Fgowl_list_layer_surfaces,
       Sgowl_list_layer_surfaces, 0, 1, 0,
       doc: /* Return a list of GowlLayerSurface GObjects on MONITOR.
MONITOR is a GowlMonitor object or nil for the focused monitor. */)
  (Lisp_Object monitor)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlMonitor *mon;
  GList *surfaces, *l;
  Lisp_Object result;

  GOWL_CHECK_RUNNING ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (count, Qnil);

  surfaces = gowl_monitor_get_layer_surfaces (mon);
  result = Qnil;
  for (l = surfaces; l != NULL; l = l->next)
    {
      GowlLayerSurface *ls = GOWL_LAYER_SURFACE (l->data);
      result = Fcons (cmacs_gobject_wrap (G_OBJECT (ls)), result);
    }
  return unbind_to (count, Fnreverse (result));
}

DEFUN ("gowl-layer-surface-info", Fgowl_layer_surface_info,
       Sgowl_layer_surface_info, 1, 1, 0,
       doc: /* Return an alist of info about LAYER-SURFACE.
Keys: layer, mapped. */)
  (Lisp_Object layer_surface)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GObject *obj;
  GowlLayerSurface *ls;

  obj = cmacs_gobject_unwrap (layer_surface);
  if (obj == NULL || !GOWL_IS_LAYER_SURFACE (obj))
    error ("Not a GowlLayerSurface");
  ls = GOWL_LAYER_SURFACE (obj);

  return unbind_to (count, list2 (
    Fcons (intern_c_string ("layer"),
           make_fixnum (gowl_layer_surface_get_layer (ls))),
    Fcons (intern_c_string ("mapped"),
           gowl_layer_surface_is_mapped (ls) ? Qt : Qnil)));
}


/* ══════════════════════════════════════════════════════════════════════
 * Process info
 * ══════════════════════════════════════════════════════════════════════ */

DEFUN ("gowl-client-process-info", Fgowl_client_process_info,
       Sgowl_client_process_info, 1, 1, 0,
       doc: /* Return process info for CLIENT as an alist.
Keys: pid, comm, cmdline, cwd.  Values are strings or integers.
Returns nil if the PID is unavailable. */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c;
  GowlProcessInfo *info;
  Lisp_Object result;

  GOWL_CHECK_RUNNING ();
  c = gowl_resolve_client (client);
  info = gowl_client_get_process_info (c);
  if (info == NULL)
    return unbind_to (count, Qnil);

  result = list4 (
    Fcons (intern_c_string ("pid"),
           make_fixnum ((EMACS_INT) info->pid)),
    Fcons (intern_c_string ("comm"),
           info->comm ? build_string (info->comm) : Qnil),
    Fcons (intern_c_string ("cmdline"),
           info->cmdline ? build_string (info->cmdline) : Qnil),
    Fcons (intern_c_string ("cwd"),
           info->cwd ? build_string (info->cwd) : Qnil));

  gowl_process_info_free (info);
  return unbind_to (count, result);
}


/* ══════════════════════════════════════════════════════════════════════
 * Init
 * ══════════════════════════════════════════════════════════════════════ */

/* ── Key modes, keyboard layouts, focus navigation, sticky, power ────
 *
 * Thin covers over the compositor calls the same-named keybind actions
 * use, so Elisp can do what a bind does.  Each takes the gowl lock:
 * they run on Emacs's thread while the dispatch thread may be mid-key.
 */

DEFUN ("gowl-set-key-mode", Fgowl_set_key_mode, Sgowl_set_key_mode, 0, 1, 0,
       doc: /* Enter key mode MODE, or leave it when MODE is nil or "default".
A mode is a second set of binds (`gowl-add-keybind-ex' with a MODE, or a
YAML `modes:' section) consulted only while it is entered; a key not
bound in the mode goes to the focused window as usual.  The compositor
emits `mode-changed', which `cmacs-gowl-mode-changed-functions' relays. */)
  (Lisp_Object mode)
{
  GOWL_CHECK_RUNNING ();
  if (!NILP (mode))
    CHECK_STRING (mode);

  cmacs_gowl_lock ();
  gowl_compositor_set_key_mode (cmacs_gowl_compositor,
                                NILP (mode) ? NULL : SSDATA (mode));
  cmacs_gowl_unlock ();
  return Qt;
}

/* One output's settings from an alist, for `monitors:' and for a
   profile's outputs.  Every key is optional; what is not named keeps
   the "unset" sentinel gowl_monitor_config_init wrote, so a caller can
   set scale alone without also claiming position 0,0.  */
static void
cmacs_gowl_parse_monitor_config (Lisp_Object alist, GowlMonitorConfig *mc)
{
  Lisp_Object v;

  gowl_monitor_config_init (mc);
  if (NILP (alist))
    return;
  CHECK_LIST (alist);

  v = Fcdr (Fassq (intern_c_string ("width"), alist));
  if (FIXNATP (v)) mc->width = (gint) XFIXNAT (v);
  v = Fcdr (Fassq (intern_c_string ("height"), alist));
  if (FIXNATP (v)) mc->height = (gint) XFIXNAT (v);
  v = Fcdr (Fassq (intern_c_string ("refresh"), alist));
  if (NUMBERP (v)) mc->refresh = XFLOATINT (v);
  v = Fcdr (Fassq (intern_c_string ("x"), alist));
  if (FIXNUMP (v)) mc->x = (gint) XFIXNUM (v);
  v = Fcdr (Fassq (intern_c_string ("y"), alist));
  if (FIXNUMP (v)) mc->y = (gint) XFIXNUM (v);
  v = Fcdr (Fassq (intern_c_string ("scale"), alist));
  if (NUMBERP (v)) mc->scale = XFLOATINT (v);
  v = Fcdr (Fassq (intern_c_string ("transform"), alist));
  if (!NILP (v)) mc->transform = cmacs_gowl_parse_transform (v);

  /* Tri-states: absent is not the same as nil, so both are found with
     Fassq rather than read through Fcdr.  */
  v = Fassq (intern_c_string ("enabled"), alist);
  if (!NILP (v)) mc->enabled = NILP (Fcdr (v)) ? 0 : 1;
  v = Fassq (intern_c_string ("hdr"), alist);
  if (!NILP (v)) mc->hdr = NILP (Fcdr (v)) ? 0 : 1;
  v = Fassq (intern_c_string ("vrr"), alist);
  if (!NILP (v))
    {
      Lisp_Object x = Fcdr (v);

      if (EQ (x, intern_c_string ("on-demand")))
        mc->vrr = 2;
      else
        mc->vrr = NILP (x) ? 0 : 1;
    }
}

DEFUN ("gowl-monitor-hdr-capable-p", Fgowl_monitor_hdr_capable_p,
       Sgowl_monitor_hdr_capable_p, 0, 1, 0,
       doc: /* Return t if MONITOR can be driven as HDR.
MONITOR is a monitor object or nil for the focused one.

TWO things have to be true, and a nil answer does not say which.  The
DISPLAY has to advertise BT.2020 primaries AND the ST.2084 PQ transfer
function -- usually a property of the whole chain rather than the panel,
so an HDR monitor on a cable or port that cannot carry 10-bit at the
current refresh rate reports nil.  And the RENDERER has to be able to
convert colour, which wlroots implements in its Vulkan renderer alone;
under the GLES2 renderer cmacs uses for its visual effects, SDR windows
would reach the panel unconverted inside a PQ signal.

`gowl-monitor-hdr-display-capable-p' answers the first half on its own,
which is how to tell the two apart.  `hdr-unmanaged: true' in the gowl
config overrides the second.  */)
  (Lisp_Object monitor)
{
  GowlMonitor *mon;
  gboolean capable;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  mon = gowl_resolve_monitor (monitor);
  capable = mon != NULL && gowl_monitor_supports_hdr (mon);
  return unbind_to (count, capable ? Qt : Qnil);
}

DEFUN ("gowl-monitor-hdr-display-capable-p",
       Fgowl_monitor_hdr_display_capable_p,
       Sgowl_monitor_hdr_display_capable_p, 0, 1, 0,
       doc: /* Return t if MONITOR's DISPLAY advertises BT.2020 and PQ.
MONITOR is a monitor object or nil for the focused one.

Half of `gowl-monitor-hdr-capable-p', and the half somebody can do
something about.  Where this is t and that is nil, the display is
willing and the renderer is not.  */)
  (Lisp_Object monitor)
{
  GowlMonitor *mon;
  gboolean capable;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  mon = gowl_resolve_monitor (monitor);
  capable = mon != NULL && gowl_monitor_hdr_display_capable (mon);
  return unbind_to (count, capable ? Qt : Qnil);
}

DEFUN ("gowl-monitor-hdr-p", Fgowl_monitor_hdr_p, Sgowl_monitor_hdr_p,
       0, 1, 0,
       doc: /* Return t if MONITOR is currently in HDR.
MONITOR is a monitor object or nil for the focused one.  */)
  (Lisp_Object monitor)
{
  GowlMonitor *mon;
  gboolean on;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  mon = gowl_resolve_monitor (monitor);
  on = mon != NULL && gowl_monitor_get_hdr (mon);
  return unbind_to (count, on ? Qt : Qnil);
}

DEFUN ("gowl-set-monitor-hdr", Fgowl_set_monitor_hdr, Sgowl_set_monitor_hdr,
       1, 2, 0,
       doc: /* Drive MONITOR in HDR when ENABLE, in sRGB otherwise.
MONITOR is a monitor object or nil for the focused one.  Returns t when
the output is now in the requested state, nil when it refused or cannot
do HDR at all (see `gowl-monitor-hdr-capable-p').

HDR here means BT.2020 primaries, the ST.2084 PQ transfer function and
ten bits per channel, committed together -- a PQ signal at eight bits
bands visibly in dark gradients.

It does not tone-map.  SDR content is passed through, which on most
panels looks flat until an application declares its surface HDR through
wp-color-management-v1, so this belongs on a key or the bar's display
panel rather than on by default.
`cmacs-gowl-monitor-hdr-changed-functions' runs on every change,
wherever it came from.  */)
  (Lisp_Object enable, Lisp_Object monitor)
{
  GowlMonitor *mon;
  gboolean ok;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  mon = gowl_resolve_monitor (monitor);
  if (mon == NULL)
    return unbind_to (count, Qnil);
  ok = gowl_monitor_set_hdr (mon, !NILP (enable));
  return unbind_to (count, ok ? Qt : Qnil);
}

DEFUN ("gowl-set-monitor-config", Fgowl_set_monitor_config,
       Sgowl_set_monitor_config, 1, 2, 0,
       doc: /* Configure the output named KEY from SETTINGS.
KEY is a connector name ("eDP-1"), a description ("Make Model" or
"Make Model Serial", as `gowl-monitor-info' reports), or "*" for any
output.  A connector or a full description wins over a make-and-model
key, which wins over "*".

SETTINGS is an alist; every key is optional and what is absent is left
alone: `width' and `height' (a mode, together), `refresh' (Hz), `x' and
`y' (layout position), `scale', `transform' (0-7 or a symbol, as
`gowl-set-monitor-transform' takes), `enabled' (nil disables the
output), `vrr' (t, nil, or `on-demand' for adaptive sync only while a
fullscreen window says it is a game or a video) and `hdr' (t drives the
output in BT.2020 + PQ at 10 bits, where it can).

SETTINGS nil removes the entry.  This is the YAML `monitors:' section,
which an embedded session has no file to write.  Settings apply when
an output appears and on `gowl-apply-monitor-configs'.  */)
  (Lisp_Object key, Lisp_Object settings)
{
  GowlConfig *config;
  GowlMonitorConfig mc;
  specpdl_ref count;

  CHECK_STRING (key);
  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");

  if (NILP (settings))
    gowl_config_set_monitor_config (config, SSDATA (key), NULL);
  else
    {
      cmacs_gowl_parse_monitor_config (settings, &mc);
      gowl_config_set_monitor_config (config, SSDATA (key), &mc);
    }
  gowl_compositor_apply_monitor_configs (cmacs_gowl_compositor);
  return unbind_to (count, Qt);
}

/* ── The IPC socket ──────────────────────────────────────────────────
 *
 * Standalone gowl listens on $XDG_RUNTIME_DIR/gowl.sock and answers
 * one line per command; `gowl-msg' is the client.  Embedded, cmacs has
 * D-Bus, MCP and emacsctl and so never opened one, which left the
 * shell -- and every script that is not Emacs -- with no way in.
 *
 * The listener is an event source on the compositor's wl_event_loop,
 * so connections are accepted and commands answered on the dispatch
 * thread, inside the same lock a keybind runs under
 * (cmacs_gowl_dispatch_thread holds cmacs_gowl_mutex across
 * wl_event_loop_dispatch).  A command is therefore exactly as safe as
 * the key bound to it: `gowl-msg dispatch Super+Return' runs what that
 * key runs, on the thread it would have run on.  Nothing here evaluates
 * Lisp of its own -- unlike emacsctl's eval, which can wedge the
 * session.
 */

static GowlIpc *cmacs_gowl_ipc = NULL;

/* Close the socket and hand the compositor back its NULL.  Safe to
   call with nothing running; called from gowl-stop before the
   compositor (and its event loop) go.  */
static void
cmacs_gowl_ipc_shutdown (void)
{
  if (cmacs_gowl_ipc == NULL)
    return;
  if (cmacs_gowl_compositor != NULL)
    gowl_compositor_set_ipc (cmacs_gowl_compositor, NULL);
  gowl_ipc_stop (cmacs_gowl_ipc);
  g_clear_object (&cmacs_gowl_ipc);
}

DEFUN ("gowl-start-ipc", Fgowl_start_ipc, Sgowl_start_ipc, 0, 1, 0,
       doc: /* Listen for gowl IPC commands on PATH.
With PATH nil the socket is $XDG_RUNTIME_DIR/gowl.sock, which is where
the `gowl-msg' client looks, so

  gowl-msg clients | jq .
  gowl-msg focus 3
  gowl-msg dispatch Super+Return
  gowl-msg -s                    # subscribe to the event stream

work against this Emacs exactly as they do against a standalone gowl.
Returns the socket path.

Commands run on the compositor's dispatch thread, under the same lock a
keybind runs under, and do only what the compositor can already be
asked to do -- there is no eval here.  Anyone who can open the socket
can drive the desktop, so it lives in the runtime directory, which is
yours alone.

Already listening on the same path is a no-op; on a different one the
old socket is closed first.  `gowl-stop' closes it.  */)
  (Lisp_Object path)
{
  g_autoptr (GError) err = NULL;
  GowlIpc *ipc;
  specpdl_ref count;

  if (!NILP (path))
    CHECK_STRING (path);
  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  if (cmacs_gowl_ipc != NULL)
    {
      const gchar *current = gowl_ipc_get_socket_path (cmacs_gowl_ipc);

      if (NILP (path) || g_strcmp0 (current, SSDATA (path)) == 0)
        return unbind_to (count, build_string (current));
      cmacs_gowl_ipc_shutdown ();
    }

  ipc = gowl_ipc_new (NILP (path) ? NULL : SSDATA (path));
  if (!gowl_ipc_start (ipc,
                       gowl_compositor_get_event_loop (cmacs_gowl_compositor),
                       &err))
    {
      /* Copied out before the signal: a longjmp runs no g_autoptr
         cleanup.  */
      Lisp_Object msg = build_string (err != NULL ? err->message
                                      : "could not listen");
      g_object_unref (ipc);
      g_clear_error (&err);
      xsignal1 (Qgowl_error, msg);
    }

  cmacs_gowl_ipc = ipc;
  gowl_compositor_set_ipc (cmacs_gowl_compositor, ipc);
  /* window.selection under cmacs's own rules (cmacs-gowl-textfield.c):
     registered after the core methods, so it replaces gowl's.  */
  cmacs_gowl_selection_install (ipc);
  return unbind_to (count, build_string (gowl_ipc_get_socket_path (ipc)));
}

DEFUN ("gowl-stop-ipc", Fgowl_stop_ipc, Sgowl_stop_ipc, 0, 0, 0,
       doc: /* Stop listening for gowl IPC commands.
Returns t if a socket was open.  */)
  (void)
{
  gboolean was_open;
  specpdl_ref count;

  count = cmacs_gowl_lock_scoped ();
  was_open = cmacs_gowl_ipc != NULL;
  cmacs_gowl_ipc_shutdown ();
  return unbind_to (count, was_open ? Qt : Qnil);
}

DEFUN ("gowl-ipc-socket", Fgowl_ipc_socket, Sgowl_ipc_socket, 0, 0, 0,
       doc: /* Return the path of the gowl IPC socket, or nil if none.  */)
  (void)
{
  Lisp_Object result;
  specpdl_ref count;

  count = cmacs_gowl_lock_scoped ();
  result = cmacs_gowl_ipc != NULL
    ? build_string (gowl_ipc_get_socket_path (cmacs_gowl_ipc)) : Qnil;
  return unbind_to (count, result);
}

DEFUN ("gowl-apply-monitor-configs", Fgowl_apply_monitor_configs,
       Sgowl_apply_monitor_configs, 0, 0, 0,
       doc: /* Re-apply every output's configuration now.
Chooses the output profile again from what is connected, then applies
each output's settings.  The compositor does this by itself when an
output appears or goes and on `gowl-reload-config'; call it after
changing settings by hand.  */)
  (void)
{
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  gowl_compositor_apply_monitor_configs (cmacs_gowl_compositor);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-add-output-profile", Fgowl_add_output_profile,
       Sgowl_add_output_profile, 2, 2, 0,
       doc: /* Define output profile NAME over OUTPUTS.

A profile is a named set of outputs that must all be connected for it
to apply, and what each one gets while it does -- kanshi, in the
config.  OUTPUTS is a list whose elements are either an output key (a
string, as `gowl-set-monitor-config' takes) or a cons of that key and a
settings alist.  A key with no settings means "must be connected;
settings from `gowl-set-monitor-config'".

Profiles are tried in the order they were defined and the first whose
outputs are all connected wins, so define the docked profile before the
mobile one.  The choice is made again on every hotplug and on
`gowl-reload-config'; `gowl-output-profile' reports it and
`cmacs-gowl-output-profile-changed-functions' runs on a change.

Defining a name twice refines that profile rather than adding a second.

  (gowl-add-output-profile
   "docked" \='(("eDP-1" . ((enabled . nil)))
              ("Dell Inc. U2720Q" . ((x . 0) (y . 0) (scale . 1.5)))))
  (gowl-add-output-profile "mobile" \='("eDP-1"))  */)
  (Lisp_Object name, Lisp_Object outputs)
{
  GowlConfig *config;
  GowlOutputProfile *profile;
  Lisp_Object tail;
  specpdl_ref count;

  CHECK_STRING (name);
  CHECK_LIST (outputs);
  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");

  profile = gowl_config_add_output_profile (config, SSDATA (name));
  for (tail = outputs; CONSP (tail); tail = XCDR (tail))
    {
      Lisp_Object entry = XCAR (tail);
      GowlMonitorConfig mc;

      if (STRINGP (entry))
        {
          gowl_output_profile_set_output (profile, SSDATA (entry), NULL);
          continue;
        }
      if (!CONSP (entry) || !STRINGP (XCAR (entry)))
        error ("Profile output must be a string or (KEY . SETTINGS)");
      cmacs_gowl_parse_monitor_config (XCDR (entry), &mc);
      gowl_output_profile_set_output (profile, SSDATA (XCAR (entry)), &mc);
    }

  /* The new profile may already match what is plugged in. */
  gowl_compositor_select_output_profile (cmacs_gowl_compositor);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-remove-output-profile", Fgowl_remove_output_profile,
       Sgowl_remove_output_profile, 1, 1, 0,
       doc: /* Remove the output profile called NAME.
Returns t if there was one.  If it was the profile in force, the
outputs are configured again from what is left.  */)
  (Lisp_Object name)
{
  GowlConfig *config;
  gboolean removed;
  specpdl_ref count;

  CHECK_STRING (name);
  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");

  removed = gowl_config_remove_output_profile (config, SSDATA (name));
  if (removed)
    {
      /* The compositor holds a borrowed pointer to the profile that was
         just freed; apply_monitor_configs clears it before choosing
         again.  */
      gowl_compositor_apply_monitor_configs (cmacs_gowl_compositor);
    }
  return unbind_to (count, removed ? Qt : Qnil);
}

DEFUN ("gowl-output-profiles", Fgowl_output_profiles,
       Sgowl_output_profiles, 0, 0, 0,
       doc: /* Return the defined output profiles, in the order tried.
Each element is (NAME OUTPUT-KEY...).  The one in force, if any, is
`gowl-output-profile'.  */)
  (void)
{
  Lisp_Object result = Qnil;
  GowlConfig *config;
  GList *l;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);

  for (l = gowl_config_get_output_profiles (config); l != NULL; l = l->next)
    {
      const GowlOutputProfile *p = (const GowlOutputProfile *) l->data;
      GHashTableIter iter;
      gpointer k;
      Lisp_Object keys = Qnil;

      g_hash_table_iter_init (&iter, p->outputs);
      while (g_hash_table_iter_next (&iter, &k, NULL))
        keys = Fcons (build_string ((const gchar *) k), keys);
      result = Fcons (Fcons (build_string (p->name), Fnreverse (keys)),
                      result);
    }
  return unbind_to (count, Fnreverse (result));
}

DEFUN ("gowl-config-problems", Fgowl_config_problems,
       Sgowl_config_problems, 0, 0, 0,
       doc: /* Return how many problems the last config load found.
An unknown key, a misspelled one, or a value outside what a key accepts
counts as one, and each was named in a warning when it was read.  This
is what `gowl --check-config' exits non-zero on; from Lisp it is the
way to tell whether a `gowl-reload-config' was clean.  */)
  (void)
{
  GowlConfig *config;
  guint problems;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  problems = config != NULL ? gowl_config_get_problem_count (config) : 0;
  return unbind_to (count, make_fixnum ((EMACS_INT) problems));
}

DEFUN ("gowl-output-profile", Fgowl_output_profile, Sgowl_output_profile,
       0, 0, 0,
       doc: /* Return the name of the output profile in force, or nil.
A profile is a `profiles:' entry in the YAML config -- a named set of
outputs (connector names or "Make Model Serial" descriptions) and what
each gets while all of them are connected.  The compositor picks the
first that matches on every hotplug and reload and emits
`output-profile-changed', which `cmacs-gowl-output-profile-changed-functions'
relays.  */)
  (void)
{
  const gchar *name;
  Lisp_Object result;

  GOWL_CHECK_RUNNING ();
  cmacs_gowl_lock ();
  name = gowl_compositor_get_output_profile (cmacs_gowl_compositor);
  result = name != NULL ? build_string (name) : Qnil;
  cmacs_gowl_unlock ();
  return result;
}

DEFUN ("gowl-key-mode", Fgowl_key_mode, Sgowl_key_mode, 0, 0, 0,
       doc: /* Return the key mode in force, "default" when none. */)
  (void)
{
  const gchar *mode;
  Lisp_Object result;

  /* Copied under the lock: the string is the compositor's, which frees
     it on the next mode change.  */
  GOWL_CHECK_RUNNING ();
  cmacs_gowl_lock ();
  mode = gowl_compositor_get_key_mode (cmacs_gowl_compositor);
  result = build_string (mode != NULL ? mode : "default");
  cmacs_gowl_unlock ();
  return result;
}

DEFUN ("gowl-switch-keyboard-layout", Fgowl_switch_keyboard_layout,
       Sgowl_switch_keyboard_layout, 0, 1, 0,
       doc: /* Switch the active XKB layout.
WHICH is "next" (the default), "prev", or a layout index from 0, among
the layouts the config's `xkb-layout' names.  Returns t if the layout
changed, nil with a single layout or when WHICH names the current one. */)
  (Lisp_Object which)
{
  gboolean changed;

  GOWL_CHECK_RUNNING ();
  if (!NILP (which))
    CHECK_STRING (which);

  cmacs_gowl_lock ();
  changed = gowl_compositor_switch_keyboard_layout (
    cmacs_gowl_compositor, NILP (which) ? "next" : SSDATA (which));
  cmacs_gowl_unlock ();
  return changed ? Qt : Qnil;
}

DEFUN ("gowl-keyboard-layout", Fgowl_keyboard_layout, Sgowl_keyboard_layout,
       0, 0, 0,
       doc: /* Return the active keyboard layout as (NAME . INDEX), or nil.
NAME is the layout's name as the keymap gives it, e.g. "English (US)". */)
  (void)
{
  const gchar *name;
  guint index = 0;
  Lisp_Object result = Qnil;

  GOWL_CHECK_RUNNING ();
  cmacs_gowl_lock ();
  name = gowl_compositor_get_keyboard_layout (cmacs_gowl_compositor, &index);
  if (name != NULL)
    result = Fcons (build_string (name), make_fixnum ((EMACS_INT) index));
  cmacs_gowl_unlock ();
  return result;
}

DEFUN ("gowl-focus-direction", Fgowl_focus_direction, Sgowl_focus_direction,
       1, 1, 0,
       doc: /* Focus the nearest window in DIRECTION: `left', `right', `up' or `down'.
Crosses to the next monitor that way when nothing lies that way on the
focused one.  Returns t if focus moved. */)
  (Lisp_Object direction)
{
  GowlDirection dir;
  gboolean moved;

  GOWL_CHECK_RUNNING ();
  CHECK_SYMBOL (direction);
  if (EQ (direction, intern_c_string ("left")))
    dir = GOWL_DIRECTION_LEFT;
  else if (EQ (direction, intern_c_string ("right")))
    dir = GOWL_DIRECTION_RIGHT;
  else if (EQ (direction, intern_c_string ("up")))
    dir = GOWL_DIRECTION_UP;
  else if (EQ (direction, intern_c_string ("down")))
    dir = GOWL_DIRECTION_DOWN;
  else
    error ("DIRECTION must be left, right, up or down");

  cmacs_gowl_lock ();
  moved = gowl_compositor_focus_direction (cmacs_gowl_compositor, dir);
  cmacs_gowl_unlock ();
  return moved ? Qt : Qnil;
}

DEFUN ("gowl-focus-urgent", Fgowl_focus_urgent, Sgowl_focus_urgent, 0, 0, 0,
       doc: /* Focus the window marked urgent, viewing its tags if need be.
Returns t if there was one. */)
  (void)
{
  gboolean moved;

  GOWL_CHECK_RUNNING ();
  cmacs_gowl_lock ();
  moved = gowl_compositor_focus_urgent (cmacs_gowl_compositor);
  cmacs_gowl_unlock ();
  return moved ? Qt : Qnil;
}

DEFUN ("gowl-focus-last", Fgowl_focus_last, Sgowl_focus_last, 0, 0, 0,
       doc: /* Focus the window that had focus before the current one.
Its tags are viewed first when it is on another.  Returns t if there
was one. */)
  (void)
{
  gboolean moved;

  GOWL_CHECK_RUNNING ();
  cmacs_gowl_lock ();
  moved = gowl_compositor_focus_last (cmacs_gowl_compositor);
  cmacs_gowl_unlock ();
  return moved ? Qt : Qnil;
}

DEFUN ("gowl-pointer-confine", Fgowl_pointer_confine,
       Sgowl_pointer_confine, 0, 1, 0,
       doc: /* Confine the pointer to the focused window, or let it go.
MODE is `on' (or t) to confine, `off' to let go, and nil or `toggle'
to flip.  Return t if the pointer is confined afterwards.

This is the compositor's own confinement -- for a program that never
asks for pointer-constraints-v1 itself, a game under Proton being the
case it exists for.  The cursor stays inside the window's surface
whatever moves it, and with `pointer-confine-focus-pin' (the default)
sloppy focus, new windows and other programs' activation requests
cannot take the keyboard away either.  A client's own lock still wins
while it holds one.

It goes through the same command as `gowl-msg pointer-confine', so
letting go here is exactly what the escape key (Super+Ctrl+Escape)
does: a window confined by a `confine-pointer' rule is not taken
straight back by that rule.  The compositor emits
`pointer-confine-changed', which runs
`cmacs-gowl-pointer-confine-changed-functions'. */)
  (Lisp_Object mode)
{
  const gchar *line;
  gchar *reply;
  gboolean active;

  GOWL_CHECK_RUNNING ();
  if (NILP (mode) || EQ (mode, intern_c_string ("toggle")))
    line = "pointer-confine toggle";
  else if (EQ (mode, Qt) || EQ (mode, intern_c_string ("on")))
    line = "pointer-confine on";
  else if (EQ (mode, intern_c_string ("off")))
    line = "pointer-confine off";
  else
    error ("MODE must be on, off, toggle or nil");

  cmacs_gowl_lock ();
  reply = gowl_compositor_run_command (cmacs_gowl_compositor, line);
  active = gowl_compositor_pointer_confine_is_active (cmacs_gowl_compositor);
  cmacs_gowl_unlock ();
  g_free (reply);
  return active ? Qt : Qnil;
}

DEFUN ("gowl-pointer-confine-client", Fgowl_pointer_confine_client,
       Sgowl_pointer_confine_client, 0, 0, 0,
       doc: /* Return the client the pointer is confined to, or nil.
Only the compositor's own confinement (`gowl-pointer-confine', a
`confine-pointer' rule); a client's pointer-constraints-v1 lock is not
reported here.  `(gowl-run-command "pointer-confine")' answers the
whole state as JSON. */)
  (void)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c;

  if (cmacs_gowl_compositor == NULL)
    return unbind_to (lock_count, Qnil);
  c = gowl_compositor_get_pointer_confine_client (cmacs_gowl_compositor);
  if (c == NULL)
    return unbind_to (lock_count, Qnil);
  return unbind_to (lock_count, cmacs_gobject_wrap (G_OBJECT (c)));
}

DEFUN ("gowl-set-outputs-powered", Fgowl_set_outputs_powered,
       Sgowl_set_outputs_powered, 1, 1, 0,
       doc: /* Power every output on (ON non-nil) or off.
A powered-off output keeps its place and its windows; input half a
second later, or `gowl-set-outputs-powered' with ON, brings it back.
The compositor emits `output-power-changed' per output. */)
  (Lisp_Object on)
{
  GOWL_CHECK_RUNNING ();
  cmacs_gowl_lock ();
  gowl_compositor_set_outputs_powered (cmacs_gowl_compositor, !NILP (on));
  cmacs_gowl_unlock ();
  return Qt;
}

DEFUN ("gowl-outputs-powered-off-p", Fgowl_outputs_powered_off_p,
       Sgowl_outputs_powered_off_p, 0, 0, 0,
       doc: /* Return t if at least one output is powered off. */)
  (void)
{
  gboolean off;

  GOWL_CHECK_RUNNING ();
  cmacs_gowl_lock ();
  off = gowl_compositor_any_output_powered_off (cmacs_gowl_compositor);
  cmacs_gowl_unlock ();
  return off ? Qt : Qnil;
}

DEFUN ("gowl-client-sticky-p", Fgowl_client_sticky_p, Sgowl_client_sticky_p,
       1, 1, 0,
       doc: /* Return t if CLIENT is pinned to every tag of its monitor. */)
  (Lisp_Object client)
{
  specpdl_ref count = cmacs_gowl_lock_scoped ();
  GowlClient *c = gowl_resolve_client (client);

  return unbind_to (count, gowl_client_get_sticky (c) ? Qt : Qnil);
}

DEFUN ("gowl-set-client-sticky", Fgowl_set_client_sticky,
       Sgowl_set_client_sticky, 2, 2, 0,
       doc: /* Pin CLIENT to every tag of its monitor (STICKY non-nil) or unpin it.
The window keeps its own tags, so unpinning puts it back where it was.
Only a floating window is pinned: pinning a tiled one floats it in place,
since a tile on every tag would be tiled into every tag's layout, and
tiling it again unpins it. */)
  (Lisp_Object client, Lisp_Object sticky)
{
  specpdl_ref lock_count = cmacs_gowl_lock_scoped ();
  GowlClient *c = gowl_resolve_client (client);

  GOWL_CHECK_RUNNING ();
  gowl_client_set_sticky (c, !NILP (sticky));
  return unbind_to (lock_count, Qt);
}

/* ── Binds beyond a key: modes, buttons, gestures, input devices ──── */

DEFUN ("gowl-add-keybind-ex", Fgowl_add_keybind_ex, Sgowl_add_keybind_ex,
       2, 8, 0,
       doc: /* Add a keybind with a mode and flags.
KEY, ACTION, ARG and DESC are as in `gowl-add-keybind'.  MODE is the key
mode the bind belongs to (nil or "default" for the default mode; see
`gowl-set-key-mode').  Non-nil LOCKED lets the bind run while the
session is locked; non-nil RELEASE runs it on the key's release; non-nil
NO-REPEAT stops it repeating while the key is held.  */)
  (Lisp_Object key, Lisp_Object action, Lisp_Object arg, Lisp_Object desc,
   Lisp_Object mode, Lisp_Object locked, Lisp_Object release,
   Lisp_Object no_repeat)
{
  GowlConfig *config;
  guint modifiers, keysym;
  gint action_val;
  guint flags = GOWL_KEYBIND_FLAG_NONE;
  specpdl_ref count;

  CHECK_STRING (key);
  GOWL_CHECK_RUNNING ();

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");
  if (!gowl_keybind_parse (SSDATA (key), &modifiers, &keysym))
    error ("Invalid key string: %s", SSDATA (key));
  if (FIXNUMP (action))
    action_val = (gint) XFIXNUM (action);
  else if (SYMBOLP (action))
    {
      if (!cmacs_gowl_action_from_name (SSDATA (SYMBOL_NAME (action)),
                                        &action_val))
        error ("Unknown action: %s", SSDATA (SYMBOL_NAME (action)));
    }
  else
    error ("ACTION must be an integer or symbol");
  if (!NILP (locked))
    flags |= GOWL_KEYBIND_FLAG_LOCKED;
  if (!NILP (release))
    flags |= GOWL_KEYBIND_FLAG_RELEASE;
  if (!NILP (no_repeat))
    flags |= GOWL_KEYBIND_FLAG_NO_REPEAT;

  gowl_config_add_keybind_ex (config, modifiers, keysym, action_val,
                              STRINGP (arg) ? SSDATA (arg) : NULL,
                              STRINGP (desc) ? SSDATA (desc) : NULL,
                              STRINGP (mode) ? SSDATA (mode) : NULL,
                              flags);
  gowl_config_add_keybind_ex (cmacs_gowl_lisp_record (), modifiers, keysym,
                              action_val,
                              STRINGP (arg) ? SSDATA (arg) : NULL,
                              STRINGP (desc) ? SSDATA (desc) : NULL,
                              STRINGP (mode) ? SSDATA (mode) : NULL,
                              flags);
  return unbind_to (count, Qt);
}

/* Resolve ACTION the way `gowl-add-keybind' does. */
static gint
cmacs_gowl_action_arg (Lisp_Object action)
{
  gint action_val;

  if (FIXNUMP (action))
    return (gint) XFIXNUM (action);
  if (SYMBOLP (action)
      && cmacs_gowl_action_from_name (SSDATA (SYMBOL_NAME (action)),
                                      &action_val))
    return action_val;
  if (SYMBOLP (action))
    error ("Unknown action: %s", SSDATA (SYMBOL_NAME (action)));
  error ("ACTION must be an integer or symbol");
}

DEFUN ("gowl-add-mousebind", Fgowl_add_mousebind, Sgowl_add_mousebind,
       2, 4, 0,
       doc: /* Bind pointer BUTTON to ACTION.
BUTTON is a string like "Super+Button1", "Super+Right" or
"Super+WheelUp" (Button1..9, Left/Middle/Right/Side/Extra/Task,
WheelUp/Down/Left/Right).  ACTION, ARG and DESC are as in
`gowl-add-keybind'; `move-window' and `resize-window' start the
interactive grabs.  A bind for the same button and modifiers -- the
shipped Super+Button1 and Super+Button3 included -- is replaced. */)
  (Lisp_Object button, Lisp_Object action, Lisp_Object arg, Lisp_Object desc)
{
  GowlConfig *config;
  guint modifiers, code;
  gint action_val;
  specpdl_ref count;

  CHECK_STRING (button);
  GOWL_CHECK_RUNNING ();
  action_val = cmacs_gowl_action_arg (action);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");
  if (!gowl_mousebind_parse (SSDATA (button), &modifiers, &code))
    error ("Invalid button string: %s", SSDATA (button));
  gowl_config_add_mousebind (config, modifiers, code, action_val,
                             STRINGP (arg) ? SSDATA (arg) : NULL,
                             STRINGP (desc) ? SSDATA (desc) : NULL);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-remove-mousebind", Fgowl_remove_mousebind, Sgowl_remove_mousebind,
       1, 1, 0,
       doc: /* Remove the pointer bind for BUTTON (a string as in `gowl-add-mousebind').
Returns the number of binds removed. */)
  (Lisp_Object button)
{
  GowlConfig *config;
  guint modifiers, code;
  guint removed;
  specpdl_ref count;

  CHECK_STRING (button);
  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");
  if (!gowl_mousebind_parse (SSDATA (button), &modifiers, &code))
    error ("Invalid button string: %s", SSDATA (button));
  removed = gowl_config_remove_mousebind (config, modifiers, code);
  return unbind_to (count, make_fixnum ((EMACS_INT) removed));
}

DEFUN ("gowl-list-mousebinds", Fgowl_list_mousebinds, Sgowl_list_mousebinds,
       0, 0, 0,
       doc: /* Return the pointer binds as a list of alists.
Each alist has keys: button, action, arg, desc. */)
  (void)
{
  GowlConfig *config;
  GArray *binds;
  Lisp_Object result = Qnil;
  guint i;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  binds = gowl_config_get_mousebinds (config);
  for (i = 0; binds != NULL && i < binds->len; i++)
    {
      GowlMousebindEntry *mb = &g_array_index (binds, GowlMousebindEntry, i);
      gchar *str = gowl_mousebind_to_string (mb->modifiers, mb->button);
      const gchar *nick = cmacs_gowl_action_to_name (mb->action);

      result = Fcons (list4 (
        Fcons (intern_c_string ("button"), build_string (str ? str : "")),
        Fcons (intern_c_string ("action"),
               nick ? intern (nick) : make_fixnum (mb->action)),
        Fcons (intern_c_string ("arg"),
               mb->arg ? build_string (mb->arg) : Qnil),
        Fcons (intern_c_string ("desc"),
               mb->desc ? build_string (mb->desc) : Qnil)), result);
      g_free (str);
    }
  return unbind_to (count, Fnreverse (result));
}

DEFUN ("gowl-add-gesture", Fgowl_add_gesture, Sgowl_add_gesture, 2, 4, 0,
       doc: /* Bind touchpad GESTURE to ACTION.
GESTURE is "swipe-<left|right|up|down>-<fingers>" or
"pinch-<in|out>-<fingers>" with three or four fingers.  ACTION, ARG and
DESC are as in `gowl-add-keybind'.  A finger count with any gesture
bound is the compositor's for every gesture of that count: the cube and
the overview no longer see it, nor does the focused application. */)
  (Lisp_Object gesture, Lisp_Object action, Lisp_Object arg, Lisp_Object desc)
{
  GowlConfig *config;
  GowlGestureKind kind;
  GowlGestureDirection dir;
  guint fingers;
  gint action_val;
  specpdl_ref count;

  CHECK_STRING (gesture);
  GOWL_CHECK_RUNNING ();
  action_val = cmacs_gowl_action_arg (action);

  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");
  if (!gowl_gesture_parse (SSDATA (gesture), &kind, &dir, &fingers))
    error ("Invalid gesture string: %s", SSDATA (gesture));
  gowl_config_add_gesture (config, kind, dir, fingers, action_val,
                           STRINGP (arg) ? SSDATA (arg) : NULL,
                           STRINGP (desc) ? SSDATA (desc) : NULL);
  return unbind_to (count, Qt);
}

DEFUN ("gowl-list-gestures", Fgowl_list_gestures, Sgowl_list_gestures,
       0, 0, 0,
       doc: /* Return the gesture binds as a list of alists.
Each alist has keys: gesture, action, arg, desc. */)
  (void)
{
  GowlConfig *config;
  GArray *binds;
  Lisp_Object result = Qnil;
  guint i;
  specpdl_ref count;

  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    return unbind_to (count, Qnil);
  binds = gowl_config_get_gestures (config);
  for (i = 0; binds != NULL && i < binds->len; i++)
    {
      GowlGestureEntry *ge = &g_array_index (binds, GowlGestureEntry, i);
      gchar *str = gowl_gesture_to_string ((GowlGestureKind) ge->kind,
                                           (GowlGestureDirection) ge->direction,
                                           ge->fingers);
      const gchar *nick = cmacs_gowl_action_to_name (ge->action);

      result = Fcons (list4 (
        Fcons (intern_c_string ("gesture"), build_string (str)),
        Fcons (intern_c_string ("action"),
               nick ? intern (nick) : make_fixnum (ge->action)),
        Fcons (intern_c_string ("arg"),
               ge->arg ? build_string (ge->arg) : Qnil),
        Fcons (intern_c_string ("desc"),
               ge->desc ? build_string (ge->desc) : Qnil)), result);
      g_free (str);
    }
  return unbind_to (count, Fnreverse (result));
}

DEFUN ("gowl-add-input-setting", Fgowl_add_input_setting,
       Sgowl_add_input_setting, 3, 3, 0,
       doc: /* Set libinput option KEY to VALUE for the devices MATCH names.
MATCH is "touchpad", "pointer" (or "mouse"), "keyboard", "*", or a glob
on the device name as libinput reports it.  KEY and VALUE are strings as
in the YAML `input:' section -- "tap" "true", "accel-profile" "flat",
"accel-speed" "-0.3".  Applied to matching devices, present and future,
by `gowl-apply-input-config'. */)
  (Lisp_Object match, Lisp_Object key, Lisp_Object value)
{
  GowlConfig *config;
  specpdl_ref count;

  CHECK_STRING (match);
  CHECK_STRING (key);
  CHECK_STRING (value);
  GOWL_CHECK_RUNNING ();
  count = cmacs_gowl_lock_scoped ();
  config = gowl_compositor_get_config (cmacs_gowl_compositor);
  if (config == NULL)
    error ("No gowl config loaded");
  gowl_config_add_input_setting (config, SSDATA (match), SSDATA (key),
                                 SSDATA (value));
  return unbind_to (count, Qt);
}

DEFUN ("gowl-apply-input-config", Fgowl_apply_input_config,
       Sgowl_apply_input_config, 0, 0, 0,
       doc: /* Apply the `input:' settings and the xkb-* keymap to every device now.
`gowl-add-input-setting' only records; this is what makes it take
effect on devices already plugged in.  New devices get it on arrival. */)
  (void)
{
  GOWL_CHECK_RUNNING ();
  cmacs_gowl_lock ();
  gowl_compositor_apply_input_config (cmacs_gowl_compositor);
  gowl_compositor_apply_keymap (cmacs_gowl_compositor);
  cmacs_gowl_unlock ();
  return Qt;
}

/* ── Layouts written in Elisp ────────────────────────────────────────
 *
 * A Lisp layout is a function of (MONITOR AREA CLIENTS) that returns a
 * list of (CLIENT X Y WIDTH HEIGHT).  It is registered with gowl's
 * layout registry under a name and a bar symbol like any module
 * layout, so `gowl-set-layout', `gowl-cycle-layout', the `set_layout'
 * keybind action and the bar all treat it as one.
 *
 * The arrange callback runs on the compositor's dispatch thread, under
 * the gowl lock, exactly as a Lisp signal handler connected with
 * `gobject-connect' does (see cmacs-gclosure.c): the function is called
 * guarded, so an error or a throw in it is reported, not fatal, and
 * that arrange simply places nothing.  Keep such a function quick --
 * pure arithmetic over the list it is given.  It runs with the gowl
 * lock held (every caller of an arrange holds it), so a layout that
 * blocks freezes the desktop, and `gowl-stop' from one is refused
 * (cmacs_gowl_lock_depth) instead of deadlocking on the join.
 *
 * It runs on the LISP thread, never on the compositor's.  An arrange
 * asked for from the compositor thread queues itself back here rather
 * than calling Lisp there; see cmacs_gowl_lisp_layout_arrange. */

static Lisp_Object cmacs_gowl_lisp_layouts;  /* alist (NAME . FUNCTION) */

/* Re-arrange one monitor on the Lisp thread; see the arrange function. */
static gboolean
cmacs_gowl_lisp_layout_retry_idle (gpointer data)
{
  GowlMonitor *mon = data;

  if (cmacs_gowl_compositor != NULL && GOWL_IS_MONITOR (mon))
    {
      cmacs_gowl_lock ();
      g_object_set_data (G_OBJECT (mon), "cmacs-lisp-arrange-queued", NULL);
      gowl_compositor_arrange (cmacs_gowl_compositor, mon);
      cmacs_gowl_unlock ();
    }
  return G_SOURCE_REMOVE;
}

static void
cmacs_gowl_lisp_layout_retry_free (gpointer data)
{
  /* Possibly the last reference to an unplugged monitor.  */
  cmacs_gowl_release_gobject (data);
}

static void
cmacs_gowl_lisp_layout_arrange (GowlCompositor *comp, GowlMonitor *mon)
{
  GowlLayoutEntry *entry;
  Lisp_Object cell, func, result, clients_list = Qnil;
  GList *clients, *l;
  gint x, y, w, h;

  entry = gowl_layout_get (comp, mon);
  if (entry == NULL || entry->name == NULL)
    return;

  /*
   * A LAYOUT CANNOT BE DEFERRED AND CANNOT RUN HERE.
   *
   * Arranging happens on whichever thread asked, and most of the time
   * that is the compositor's dispatch thread -- a window mapped, a tag
   * changed, something resized.  Running the Elisp function there
   * builds Lisp objects and calls a Lisp function beside a main thread
   * that may be in the middle of doing the same, on the same specpdl.
   * cmacs-glib-loop.h sets out what that does; the short version is a
   * SIGSEGV somewhere else entirely, later.
   *
   * But unlike a signal handler this one has an ANSWER the caller needs
   * -- where each window goes -- so it cannot simply be queued and
   * forgotten.  What is queued instead is the arrange ITSELF: come back
   * on the Lisp thread and do the whole thing properly.  The windows
   * keep the positions they had for one turn of the main loop and then
   * move, which is a flicker on a tag switch and nothing at all the
   * rest of the time.
   *
   * The flag stops a burst of arrangements queueing a burst of
   * retries; whichever one runs does the current state anyway.
   */
  if (!cmacs_glib_on_main_thread ())
    {
      if (g_object_get_data (G_OBJECT (mon),
                             "cmacs-lisp-arrange-queued") == NULL)
        {
          g_object_set_data (G_OBJECT (mon), "cmacs-lisp-arrange-queued",
                             GINT_TO_POINTER (1));
          cmacs_glib_invoke_on_main (cmacs_gowl_lisp_layout_retry_idle,
                                     g_object_ref (mon),
                                     cmacs_gowl_lisp_layout_retry_free);
        }
      return;
    }
  cell = Fassoc (build_string (entry->name), cmacs_gowl_lisp_layouts, Qnil);
  if (NILP (cell))
    return;
  func = XCDR (cell);

  gowl_monitor_get_window_area (mon, &x, &y, &w, &h);
  /* Kept (with a reference each, so no address can be reused while
     Lisp runs) to check the answer against: a layout places the windows
     it was given and nothing else.  */
  clients = gowl_compositor_tiling_clients (comp, mon);
  for (l = clients; l != NULL; l = l->next)
    {
      g_object_ref (l->data);
      clients_list = Fcons (cmacs_gobject_wrap (G_OBJECT (l->data)),
                            clients_list);
    }
  clients_list = Fnreverse (clients_list);

  {
    Lisp_Object args[3];
    specpdl_ref dbg_count = SPECPDL_INDEX ();

    args[0] = cmacs_gobject_wrap (G_OBJECT (mon));
    args[1] = list4 (make_fixnum (x), make_fixnum (y),
                     make_fixnum (w), make_fixnum (h));
    args[2] = clients_list;
    /* The function runs with the gowl lock held, so no debugger in it
       (see cmacs_gowl_lock_scoped): a recursive edit under the lock is
       a frozen session.  An error is still reported in *Messages*.  */
    specbind (Qinhibit_debugger, Qt);
    /* Nor a prompt, for the same reason: a minibuffer read is the same
       recursive edit, waiting for a key only the dispatch thread can
       deliver while the dispatch thread waits for the lock held here.
       `y-or-n-p' in a layout, or an autoload asking about unsafe local
       variables, froze the session.  With this it signals
       `inhibited-interaction' instead, which the call below reports.  */
    specbind (intern ("inhibit-interaction"), Qt);
    /* As cmacs-gclosure.c: an error while Emacs waits for input would
       otherwise abort rather than be caught, and a throw would leave
       this function, GLib and the lock behind.  */
    result = cmacs_dispatch_safe_callN_value (func, 3, args);
    unbind_to (dbg_count, Qnil);
  }

  /* Apply what came back: every (CLIENT X Y W H) whose client is one of
     the tiled windows passed in.  Anything else is skipped, not fatal:
     malformed, or any other live window -- an embedded one (whose place
     is Emacs's), a staged one, a floating one, one on another output --
     which a buggy layout could otherwise move.  */
  for (; CONSP (result); result = XCDR (result))
    {
      Lisp_Object p = XCAR (result);
      Lisp_Object lc, lx, ly, lw, lh;
      GObject *obj;

      /* `nth' signals on a dotted list, and nothing would catch it.  */
      lc = CAR_SAFE (p), p = CDR_SAFE (p);
      lx = CAR_SAFE (p), p = CDR_SAFE (p);
      ly = CAR_SAFE (p), p = CDR_SAFE (p);
      lw = CAR_SAFE (p), p = CDR_SAFE (p);
      lh = CAR_SAFE (p);
      if (!FIXNUMP (lx) || !FIXNUMP (ly) || !FIXNUMP (lw) || !FIXNUMP (lh))
        continue;
      obj = cmacs_gobject_unwrap (lc);
      if (obj == NULL || !GOWL_IS_CLIENT (obj)
          || g_list_find (clients, obj) == NULL
          || gowl_client_is_destroyed (GOWL_CLIENT (obj)))
        continue;
      gowl_compositor_place_client (comp, GOWL_CLIENT (obj),
                                    (gint) XFIXNUM (lx), (gint) XFIXNUM (ly),
                                    (gint) XFIXNUM (lw), (gint) XFIXNUM (lh));
    }
  g_list_free_full (clients, g_object_unref);
}

DEFUN ("gowl-register-layout", Fgowl_register_layout, Sgowl_register_layout,
       3, 3, 0,
       doc: /* Register an Elisp layout NAME with bar SYMBOL, arranged by FUNCTION.
FUNCTION is called with three arguments: the GowlMonitor, the window
area as (X Y WIDTH HEIGHT), and the list of tiled clients on it in
stack order.  It returns a list of (CLIENT X Y WIDTH HEIGHT) placements
in layout coordinates, borders included; a client left out keeps its
place, and a placement for any window not in the list it was given
(floating, embedded, on another output) is ignored.  Re-registering
NAME replaces the function.

Once registered the layout is one of `gowl-list-layouts': select it with
`gowl-set-layout', cycle to it, or bind `set-layout' to it.

FUNCTION runs on the Lisp thread every time the monitor is arranged, so
keep it to arithmetic over its arguments.  An error in it is reported in
*Messages* and leaves the windows where they were.

It runs while the gowl lock is held, so the whole desktop -- every
window's input and frames -- waits for it to return.  It must not
block: no prompts, no `sleep-for', no processes waited on, no I/O
beyond the trivial.  It must not stop the compositor either:
`gowl-stop' called from inside it signals an error rather than
deadlock.  Defer anything slow to a timer.

An arrange asked for by the compositor itself -- a window mapping, a tag
changing -- happens on its own thread, where Elisp must not run at all.
That arrange is queued back to this thread instead, so the windows keep
their old places for one turn of the main loop and then move.  */)
  (Lisp_Object name, Lisp_Object symbol, Lisp_Object function)
{
  Lisp_Object cell;

  CHECK_STRING (name);
  CHECK_STRING (symbol);
  CHECK_TYPE (FUNCTIONP (function), Qfunctionp, function);
  GOWL_CHECK_RUNNING ();

  cell = Fassoc (name, cmacs_gowl_lisp_layouts, Qnil);
  if (NILP (cell))
    cmacs_gowl_lisp_layouts = Fcons (Fcons (name, function),
                                     cmacs_gowl_lisp_layouts);
  else
    XSETCDR (cell, function);

  cmacs_gowl_lock ();
  gowl_layout_register (cmacs_gowl_compositor, SSDATA (name), SSDATA (symbol),
                        cmacs_gowl_lisp_layout_arrange, NULL);
  cmacs_gowl_unlock ();
  return Qt;
}

DEFUN ("gowl-unregister-layout", Fgowl_unregister_layout,
       Sgowl_unregister_layout, 1, 1, 0,
       doc: /* Remove the Elisp layout NAME.
A monitor using it falls back to the first registered layout.  Returns
t if there was such a layout. */)
  (Lisp_Object name)
{
  Lisp_Object cell;
  gboolean removed;

  CHECK_STRING (name);
  GOWL_CHECK_RUNNING ();

  cell = Fassoc (name, cmacs_gowl_lisp_layouts, Qnil);
  if (NILP (cell))
    return Qnil;
  cmacs_gowl_lisp_layouts = Fdelq (cell, cmacs_gowl_lisp_layouts);
  cmacs_gowl_lock ();
  removed = gowl_layout_unregister (cmacs_gowl_compositor, SSDATA (name));
  cmacs_gowl_unlock ();
  return removed ? Qt : Qnil;
}

/* ── D-Bus signals for the compositor's events ───────────────────────
 *
 * org.cmacs.Editor1.Compositor had methods and no signals, so anything
 * outside the process had to poll.  These handlers run on the
 * dispatch thread and only build a variant and hand it to
 * g_dbus_connection_emit_signal, which is thread-safe; with no D-Bus
 * connection up the emit helper does nothing. */

#define CMACS_GOWL_DBUS_PATH  "/org/cmacs/Editor"
#define CMACS_GOWL_DBUS_IFACE "org.cmacs.Editor1.Compositor"

/* S as a string a GVariant will take: "" for NULL, S itself when it
   is valid UTF-8, else a repaired copy stored in *OWNED for the caller
   to free.  Window titles and app ids are whatever the client sent --
   an X11 WM_NAME of type STRING is Latin-1, a hostile client sends
   anything -- and g_variant_new_string refuses invalid UTF-8 with a
   critical and NULL: the "(ss)" builder then leaked its first child
   and the signal went out with no body, on every title change.  */
static const gchar *
cmacs_gowl_dbus_utf8 (const gchar *s, gchar **owned)
{
  *owned = NULL;
  if (s == NULL)
    return "";
  if (g_utf8_validate (s, -1, NULL))
    return s;
  *owned = g_utf8_make_valid (s, -1);
  return *owned;
}

static void
cmacs_gowl_dbus_client_signal (const gchar *name, GowlClient *c)
{
  g_autofree gchar *app_id_owned = NULL;
  g_autofree gchar *title_owned = NULL;
  const gchar *app_id;
  const gchar *title;

  app_id = cmacs_gowl_dbus_utf8 (c != NULL ? gowl_client_get_app_id (c)
                                 : NULL, &app_id_owned);
  title = cmacs_gowl_dbus_utf8 (c != NULL ? gowl_client_get_title (c)
                                : NULL, &title_owned);
  cmacs_dbus_emit_signal (CMACS_GOWL_DBUS_PATH, CMACS_GOWL_DBUS_IFACE, name,
                          g_variant_new ("(ss)", app_id, title));
}

static void
cmacs_gowl_on_client_added_dbus (GowlCompositor *comp, GowlClient *c,
                                 gpointer data)
{
  (void) comp; (void) data;
  cmacs_gowl_dbus_client_signal ("ClientAdded", c);
}

static void
cmacs_gowl_on_client_removed_dbus (GowlCompositor *comp, GowlClient *c,
                                   gpointer data)
{
  (void) comp; (void) data;
  cmacs_gowl_dbus_client_signal ("ClientRemoved", c);
}

static void
cmacs_gowl_on_focus_changed_dbus (GowlCompositor *comp, GowlClient *c,
                                  gpointer data)
{
  (void) comp; (void) data;
  cmacs_gowl_dbus_client_signal ("FocusChanged", c);
}

static void
cmacs_gowl_on_mode_changed_dbus (GowlCompositor *comp, const gchar *mode,
                                 gpointer data)
{
  (void) comp; (void) data;
  cmacs_dbus_emit_signal (CMACS_GOWL_DBUS_PATH, CMACS_GOWL_DBUS_IFACE,
                          "ModeChanged",
                          g_variant_new ("(s)", mode != NULL ? mode : "default"));
}

static void
cmacs_gowl_on_layout_switched_dbus (GowlCompositor *comp, const gchar *name,
                                    guint index, gpointer data)
{
  (void) comp; (void) data;
  cmacs_dbus_emit_signal (CMACS_GOWL_DBUS_PATH, CMACS_GOWL_DBUS_IFACE,
                          "KeyboardLayoutChanged",
                          g_variant_new ("(su)", name != NULL ? name : "",
                                         index));
}

static void
cmacs_gowl_on_monitor_hdr_dbus (GowlCompositor *comp, GowlMonitor *m,
                                gboolean on, gpointer data)
{
  const gchar *name = m != NULL ? gowl_monitor_get_name (m) : NULL;
  (void) comp; (void) data;
  cmacs_dbus_emit_signal (CMACS_GOWL_DBUS_PATH, CMACS_GOWL_DBUS_IFACE,
                          "MonitorHdrChanged",
                          g_variant_new ("(sb)", name != NULL ? name : "", on));
}

static void
cmacs_gowl_on_output_profile_dbus (GowlCompositor *comp, const gchar *name,
                                   gpointer data)
{
  (void) comp; (void) data;
  cmacs_dbus_emit_signal (CMACS_GOWL_DBUS_PATH, CMACS_GOWL_DBUS_IFACE,
                          "OutputProfileChanged",
                          g_variant_new ("(s)", name != NULL ? name : ""));
}

static void
cmacs_gowl_on_title_changed_dbus (GowlCompositor *comp, GowlClient *c,
                                  gpointer data)
{
  (void) comp; (void) data;
  cmacs_gowl_dbus_client_signal ("ClientTitleChanged", c);
}

static void
cmacs_gowl_on_lock_changed_dbus (GowlCompositor *comp, gboolean locked,
                                 gpointer data)
{
  (void) comp; (void) data;
  cmacs_dbus_emit_signal (CMACS_GOWL_DBUS_PATH, CMACS_GOWL_DBUS_IFACE,
                          "LockChanged", g_variant_new ("(b)", locked));
}

/* The compositor started or stopped holding the pointer in a window.
   App id rather than the client: D-Bus has no object to hand over, and
   the id is what a script keys on.  */
static void
cmacs_gowl_on_pointer_confine_dbus (GowlCompositor *comp, gboolean active,
                                    GowlClient *c, const gchar *reason,
                                    gpointer data)
{
  g_autofree gchar *app_id_owned = NULL;
  const gchar *app_id;

  (void) comp; (void) data;
  app_id = cmacs_gowl_dbus_utf8 (c != NULL ? gowl_client_get_app_id (c)
                                 : NULL, &app_id_owned);
  cmacs_dbus_emit_signal (CMACS_GOWL_DBUS_PATH, CMACS_GOWL_DBUS_IFACE,
                          "PointerConfineChanged",
                          g_variant_new ("(bss)", active, app_id,
                                         reason != NULL ? reason : ""));
}

static void
cmacs_gowl_on_output_power_dbus (GowlCompositor *comp, GowlMonitor *m,
                                 gboolean on, gpointer data)
{
  const gchar *name = m != NULL ? gowl_monitor_get_name (m) : NULL;
  (void) comp; (void) data;
  cmacs_dbus_emit_signal (CMACS_GOWL_DBUS_PATH, CMACS_GOWL_DBUS_IFACE,
                          "OutputPowerChanged",
                          g_variant_new ("(sb)", name != NULL ? name : "", on));
}

/* A module's own announcement (gowl_compositor_emit_module_event()),
   relayed as-is: the broadcast module's "on eq" / "off panic". */
static void
cmacs_gowl_on_module_event_dbus (GowlCompositor *comp, const gchar *module,
                                 const gchar *text, gpointer data)
{
  g_autofree gchar *module_owned = NULL;
  g_autofree gchar *text_owned = NULL;

  (void) comp; (void) data;
  /* A module builds its text from whatever it likes, a window's title
     included, so it is checked like one.  */
  cmacs_dbus_emit_signal (CMACS_GOWL_DBUS_PATH, CMACS_GOWL_DBUS_IFACE,
                          "ModuleEvent",
                          g_variant_new ("(ss)",
                                         cmacs_gowl_dbus_utf8 (module,
                                                               &module_owned),
                                         cmacs_gowl_dbus_utf8 (text,
                                                               &text_owned)));
}

/* Connect once per compositor; the handlers hold nothing that outlives
   it.  The record of which compositor they were connected to is
   cmacs_gowl_signals_connected_for, reset by
   cmacs_gowl_forget_compositor_state: a function-local static was
   never reset, so a compositor allocated at the address of the one
   `gowl-stop' released got no D-Bus signals at all.  */
static void
cmacs_gowl_connect_dbus_signals (GowlCompositor *comp)
{
  if (comp == NULL || cmacs_gowl_signals_connected_for == comp)
    return;
  cmacs_gowl_signals_connected_for = comp;
  g_signal_connect (comp, "client-added",
                    G_CALLBACK (cmacs_gowl_on_client_added_dbus), NULL);
  g_signal_connect (comp, "client-removed",
                    G_CALLBACK (cmacs_gowl_on_client_removed_dbus), NULL);
  g_signal_connect (comp, "focus-changed",
                    G_CALLBACK (cmacs_gowl_on_focus_changed_dbus), NULL);
  g_signal_connect (comp, "mode-changed",
                    G_CALLBACK (cmacs_gowl_on_mode_changed_dbus), NULL);
  g_signal_connect (comp, "keyboard-layout-changed",
                    G_CALLBACK (cmacs_gowl_on_layout_switched_dbus), NULL);
  g_signal_connect (comp, "output-power-changed",
                    G_CALLBACK (cmacs_gowl_on_output_power_dbus), NULL);
  g_signal_connect (comp, "output-profile-changed",
                    G_CALLBACK (cmacs_gowl_on_output_profile_dbus), NULL);
  g_signal_connect (comp, "monitor-hdr-changed",
                    G_CALLBACK (cmacs_gowl_on_monitor_hdr_dbus), NULL);
  g_signal_connect (comp, "client-title-changed",
                    G_CALLBACK (cmacs_gowl_on_title_changed_dbus), NULL);
  g_signal_connect (comp, "lock-changed",
                    G_CALLBACK (cmacs_gowl_on_lock_changed_dbus), NULL);
  g_signal_connect (comp, "pointer-confine-changed",
                    G_CALLBACK (cmacs_gowl_on_pointer_confine_dbus), NULL);
  g_signal_connect (comp, "module-event",
                    G_CALLBACK (cmacs_gowl_on_module_event_dbus), NULL);
  /* Not a D-Bus signal, but connected once per compositor like them. */
  g_signal_connect (comp, "shutdown",
                    G_CALLBACK (cmacs_gowl_on_shutdown), NULL);
}

void
syms_of_cmacs_gowl (void)
{
  syms_of_cmacs_gowl_pointer ();   /* cmacs-gowl-pointer.c */
  syms_of_cmacs_gowl_pointer_history ();
  syms_of_cmacs_gowl_textfield ();
  syms_of_cmacs_gowl_bar_slots ();
  DEFSYM (Qgowl_error, "gowl-error");

  /* The hook's plist keys are interned where they are used, not
     DEFSYM'd: other files DEFSYM :path and :success already, and a
     duplicate DEFSYM splits the symbol.  */
  DEFSYM (Qgowl_stopped_hook, "gowl-stopped-hook");
  /* The tag of a `gowl-clipboard-snapshot' value.  */
  DEFSYM (Qgowl_clipboard_snapshot, "gowl-clipboard-snapshot");
  DEFVAR_LISP ("gowl-stopped-hook", Vgowl_stopped_hook,
               doc: /* Normal hook run by `gowl-stop' after the compositor is gone.
Whatever was waiting on it -- a text-field read, a focus change, a
signal -- will never be answered, so this is where it is given up.
Runs on Emacs's thread with no gowl lock held; an error in a function
is reported and does not stop the others.  */);
  Vgowl_stopped_hook = Qnil;

  DEFSYM (Qgowl_config_reloaded_hook, "gowl-config-reloaded-hook");
  DEFVAR_LISP ("gowl-config-reloaded-hook", Vgowl_config_reloaded_hook,
               doc: /* Normal hook run after gowl's configuration was loaded again.
However it was: `gowl-reload-config', the command
`cmacs-gowl-reload-config', gowl's own `reload-config' action, `gowl-msg
reload' or an RPC.  Binds and window rules added from Lisp are already
back by then; other settings a file may have overwritten, or a reset
dropped, are for this hook.  `cmacs-gowl-mode' applies its options here.
Add a function for what your own init sets on `gowl-config-object'.

Runs on Emacs's thread with no gowl lock held.  An error in a function
is reported, and the functions after it do not run.  */);
  Vgowl_config_reloaded_hook = Qnil;

  DEFSYM (Qgowl_recording_finished_functions,
          "gowl-recording-finished-functions");
  DEFVAR_LISP ("gowl-recording-finished-functions",
               Vgowl_recording_finished_functions,
               doc: /* Abnormal hook run when a screen recording's file is finished.
Each function gets one argument, a plist
\(:path PATH :success SUCCESS :status STATUS :frames-dropped N):
PATH is the file; SUCCESS is t when the encoder ended on the end of its
input and exited 0 (the file is complete); STATUS is its exit code, or
minus the signal that ended it, or -1 when it could not be read;
N counts frames the encoder did not keep up with.

Runs on Emacs's thread once the encoder has been reaped -- after
`gowl-record-stop', which returns before that, and after a recording
that ended by itself (its window closed, its encoder died).  An error
in a function is reported and does not stop the others.  */);
  Vgowl_recording_finished_functions = Qnil;
  DEFSYM (Qnormal, "normal");
  DEFSYM (Q90, "90");
  DEFSYM (Q180, "180");
  DEFSYM (Q270, "270");
  DEFSYM (Qflipped, "flipped");
  DEFSYM (Qflipped_90, "flipped-90");
  DEFSYM (Qflipped_180, "flipped-180");
  DEFSYM (Qflipped_270, "flipped-270");

  Fput (Qgowl_error, Qerror_conditions,
        Fcons (Qgowl_error, Fcons (Qerror, Qnil)));
  Fput (Qgowl_error, Qerror_message,
        build_string ("Gowl compositor error"));

  DEFVAR_BOOL ("gowl-early-started", gowl_early_started,
               doc: /* Non-nil if the gowl compositor was started via --gowl.
`cmacs-gowl-mode' is then switched on after your init file, if it is not
on already.  Not with -q or -Q.  */);
  /* The real value is set in init_cmacs_gowl: this runs in temacs, and
     what it assigns is what the dump holds.  */
  gowl_early_started = false;

  /* Lifecycle */
  defsubr (&Sgowl_start);
  defsubr (&Sgowl_stop);
  defsubr (&Sgowl_running_p);
  defsubr (&Sgowl_socket_name);

  /* Prefix-key focus redirect */
  defsubr (&Sgowl_grant_focus_to_emacs);
  defsubr (&Sgowl_return_focus_to_embed);
  defsubr (&Sgowl_focus_redirect_active_p);
  defsubr (&Sgowl_focus_redirect_sticky_p);
  defsubr (&Sgowl_set_prefix_key_policy);

  /* Session save/restore */
  defsubr (&Sgowl_session_save);
  defsubr (&Sgowl_session_restore);

  /* App buffer support */
  defsubr (&Sgowl_client_set_geometry);
  defsubr (&Sgowl_client_add_mirror);
  defsubr (&Sgowl_client_update_mirror);
  defsubr (&Sgowl_client_remove_mirror);
  defsubr (&Sgowl_client_list_mirrors);

  /* Workspaces */
  defsubr (&Sgowl_workspace_provider_installed_p);
  defsubr (&Sgowl_install_frame_workspace_manager);
  defsubr (&Sgowl_uninstall_workspace_provider);
  defsubr (&Sgowl_workspace_create);
  defsubr (&Sgowl_workspace_switch);
  defsubr (&Sgowl_workspace_destroy);
  defsubr (&Sgowl_workspace_current);
  defsubr (&Sgowl_workspace_list);

  /* GObject accessors for full GI runtime control */
  defsubr (&Sgowl_compositor);
  defsubr (&Sgowl_config_object);
  defsubr (&Sgowl_module_manager);
  defsubr (&Sgowl_seat);
  defsubr (&Sgowl_cursor);
  defsubr (&Sgowl_keyboard_group);
  defsubr (&Sgowl_idle_manager);
  defsubr (&Sgowl_bar);

  /* Client management */
  defsubr (&Sgowl_list_clients);
  defsubr (&Sgowl_client_count);
  defsubr (&Sgowl_focused_client);
  defsubr (&Sgowl_focus_client);
  defsubr (&Sgowl_close_client);
  defsubr (&Sgowl_client_info);
  defsubr (&Sgowl_client_destroyed_p);
  defsubr (&Sgowl_move_client);
  defsubr (&Sgowl_resize_client);
  defsubr (&Sgowl_set_tags);
  defsubr (&Sgowl_toggle_client_floating);
  defsubr (&Sgowl_set_client_floating);
  defsubr (&Sgowl_toggle_client_fullscreen);
  defsubr (&Sgowl_set_client_urgent);
  defsubr (&Sgowl_move_client_to_monitor);
  defsubr (&Sgowl_client_pid);
  defsubr (&Sgowl_find_client);

  defsubr (&Sgowl_set_client_border_width);
  defsubr (&Sgowl_set_client_visible);
  defsubr (&Sgowl_arrange);
  defsubr (&Sgowl_prefloat_pid);
  defsubr (&Sgowl_pretag_pid);
  defsubr (&Sgowl_reparent_client);
  defsubr (&Sgowl_set_client_embedded);
  defsubr (&Sgowl_client_border_width);
  defsubr (&Sgowl_emacs_client);
  defsubr (&Sgowl_embed_into);
  defsubr (&Sgowl_position_embedded);

  /* Embed view (GTK widget) */
  defsubr (&Sgowl_embed_create_view);
  defsubr (&Sgowl_embed_move_view);
  defsubr (&Sgowl_embed_destroy_view);
  defsubr (&Sgowl_embed_view_p);
  defsubr (&Sgowl_embed_focus);
  defsubr (&Sgowl_embed_set_visible);
  defsubr (&Sgowl_embed_expect_client);
  defsubr (&Sgowl_embed_pending_count);

#ifdef HAVE_XWIDGETS
  /* Xwidget-based embedding */
  defsubr (&Sgowl_make_xwidget);
#endif

  /* Process control */
  defsubr (&Sgowl_spawn);

  /* Monitor management */
  defsubr (&Sgowl_list_monitors);
  defsubr (&Sgowl_monitor_count);
  defsubr (&Sgowl_focused_monitor);
  defsubr (&Sgowl_find_monitor);
  defsubr (&Sgowl_monitor_info);
  defsubr (&Sgowl_monitor_modes);
  defsubr (&Sgowl_monitor_current_mode);
  defsubr (&Sgowl_set_monitor_mode);
  defsubr (&Sgowl_monitor_position);
  defsubr (&Sgowl_set_monitor_position);
  defsubr (&Sgowl_monitor_enabled_p);
  defsubr (&Sgowl_set_monitor_enabled);
  defsubr (&Sgowl_monitor_scale);
  defsubr (&Sgowl_set_monitor_scale);
  defsubr (&Sgowl_monitor_transform);
  defsubr (&Sgowl_set_monitor_transform);

  /* Tags */
  defsubr (&Sgowl_view_tags);
  defsubr (&Sgowl_toggle_tag_view);
  defsubr (&Sgowl_toggle_client_tag);
  defsubr (&Sgowl_tag_info);

  /* Layout */
  defsubr (&Sgowl_set_mfact);
  defsubr (&Sgowl_get_mfact);
  defsubr (&Sgowl_set_nmaster);
  defsubr (&Sgowl_get_nmaster);
  defsubr (&Sgowl_set_vsplit);
  defsubr (&Sgowl_get_vsplit);
  defsubr (&Sgowl_get_layout);
  defsubr (&Sgowl_set_layout);
  defsubr (&Sgowl_list_layouts);
  defsubr (&Sgowl_cycle_layout);
  defsubr (&Sgowl_scroll_by);

  /* Keybinds */
  defsubr (&Sgowl_add_keybind);
  defsubr (&Sgowl_list_keybinds);
  defsubr (&Sgowl_run_keybind);
  defsubr (&Sgowl_remove_keybind);
  defsubr (&Sgowl_clear_keybinds);

  /* Window rules */
  defsubr (&Sgowl_add_rule);
  defsubr (&Sgowl_add_rule_full);
  defsubr (&Sgowl_add_rule_entry);
  defsubr (&Sgowl_remove_rule);
  defsubr (&Sgowl_clear_rules);
  defsubr (&Sgowl_list_rules);
  defsubr (&Sgowl_float_toggle);
  defsubr (&Sgowl_module_dispatch_key);

  /* Dropdowns */
  defsubr (&Sgowl_add_dropdown);
  defsubr (&Sgowl_remove_dropdown);
  defsubr (&Sgowl_list_dropdowns);
  defsubr (&Sgowl_dropdown_toggle);
  defsubr (&Sgowl_dropdown_refresh);

  /* Session */
  defsubr (&Sgowl_lock);
  defsubr (&Sgowl_unlock);
  defsubr (&Sgowl_locked_p);
  defsubr (&Sgowl_backdrop);
  defsubr (&Sgowl_set_backdrop);
  defsubr (&Sgowl_tag_transition);
  defsubr (&Sgowl_set_tag_transition);
  defsubr (&Sgowl_tag_transitions);
  defsubr (&Sgowl_no_fx_apps);
  defsubr (&Sgowl_set_no_fx_apps);
  defsubr (&Sgowl_water_preset);
  defsubr (&Sgowl_set_water_preset);
  defsubr (&Sgowl_water_intensity);
  defsubr (&Sgowl_set_water_intensity);
  defsubr (&Sgowl_rain_preset);
  defsubr (&Sgowl_set_rain_preset);
  defsubr (&Sgowl_rain_intensity);
  defsubr (&Sgowl_set_rain_intensity);
  defsubr (&Sgowl_fizz_preset);
  defsubr (&Sgowl_set_fizz_preset);
  defsubr (&Sgowl_fizz_intensity);
  defsubr (&Sgowl_set_fizz_intensity);
  defsubr (&Sgowl_fizz_fps);
  defsubr (&Sgowl_set_fizz_fps);
  defsubr (&Sgowl_soap_preset);
  defsubr (&Sgowl_set_soap_preset);
  defsubr (&Sgowl_soap_intensity);
  defsubr (&Sgowl_set_soap_intensity);
  defsubr (&Sgowl_soap_fps);
  defsubr (&Sgowl_set_soap_fps);
  defsubr (&Sgowl_embers_preset);
  defsubr (&Sgowl_set_embers_preset);
  defsubr (&Sgowl_embers_intensity);
  defsubr (&Sgowl_set_embers_intensity);
  defsubr (&Sgowl_embers_fps);
  defsubr (&Sgowl_set_embers_fps);
  defsubr (&Sgowl_submerged_preset);
  defsubr (&Sgowl_set_submerged_preset);
  defsubr (&Sgowl_submerged_intensity);
  defsubr (&Sgowl_set_submerged_intensity);
  defsubr (&Sgowl_submerged_fps);
  defsubr (&Sgowl_set_submerged_fps);
  defsubr (&Sgowl_dew_preset);
  defsubr (&Sgowl_set_dew_preset);
  defsubr (&Sgowl_dew_intensity);
  defsubr (&Sgowl_set_dew_intensity);
  defsubr (&Sgowl_dew_fps);
  defsubr (&Sgowl_set_dew_fps);
  defsubr (&Sgowl_set_lightning);
  defsubr (&Sgowl_set_bokeh);
  defsubr (&Sgowl_leaves_preset);
  defsubr (&Sgowl_set_leaves_preset);
  defsubr (&Sgowl_leaves_intensity);
  defsubr (&Sgowl_set_leaves_intensity);
  defsubr (&Sgowl_leaves_fps);
  defsubr (&Sgowl_set_leaves_fps);
  defsubr (&Sgowl_snow_preset);
  defsubr (&Sgowl_set_snow_preset);
  defsubr (&Sgowl_snow_intensity);
  defsubr (&Sgowl_set_snow_intensity);
  defsubr (&Sgowl_snow_fps);
  defsubr (&Sgowl_set_snow_fps);
  defsubr (&Sgowl_water_fps);
  defsubr (&Sgowl_set_water_fps);
  defsubr (&Sgowl_rain_fps);
  defsubr (&Sgowl_set_rain_fps);
  defsubr (&Sgowl_lock_command);
  defsubr (&Sgowl_set_lock_command);
  defsubr (&Sgowl_lock_on_suspend_p);
  defsubr (&Sgowl_set_lock_on_suspend);
  defsubr (&Sgowl_reload_config);
  defsubr (&Sgowl_reload_config_from_search_path);
  defsubr (&Sgowl_get_palette);
  defsubr (&Sgowl_set_palette);
  defsubr (&Sgowl_list_palettes);
  defsubr (&Sgowl_set_border_colors);
  defsubr (&Sgowl_get_border_color_specs);
  defsubr (&Sgowl_start_recording);
  defsubr (&Sgowl_drain_recording);
  defsubr (&Sgowl_stop_recording);
  defsubr (&Sgowl_recording_status);
  defsubr (&Sgowl_recording_active_p);
  defsubr (&Sgowl_config_get);
  defsubr (&Sgowl_config_generate_yaml);
  defsubr (&Sgowl_set_tray);
  defsubr (&Sgowl_set_force_seat_keyboard);
  defsubr (&Sgowl_seat_has_keyboard_p);
  defsubr (&Sgowl_tray_serving_p);
  defsubr (&Sgowl_tray_items);
  defsubr (&Sgowl_tray_activate);
  defsubr (&Sgowl_tray_secondary_activate);
  defsubr (&Sgowl_tray_context_menu);
  defsubr (&Sgowl_tray_menu_refresh);
  defsubr (&Sgowl_tray_menu);
  defsubr (&Sgowl_tray_menu_click);
  defsubr (&Sgowl_menu_available_p);
  defsubr (&Sgowl_menu_source);
  defsubr (&Sgowl_menu_reload);
  defsubr (&Sgowl_menu_resolve);
  defsubr (&Sgowl_menu_title);
  defsubr (&Sgowl_menu_items);
  defsubr (&Sgowl_menu_activate);
  defsubr (&Sgowl_menu_parent);
  defsubr (&Sgowl_crt_p);
  defsubr (&Sgowl_set_crt);
  defsubr (&Sgowl_set_crt_preset);
  defsubr (&Sgowl_set_crt_look);

  /* Key modes, keyboard layouts, focus navigation, sticky, power */
  defsubr (&Sgowl_set_key_mode);
  defsubr (&Sgowl_key_mode);
  defsubr (&Sgowl_output_profile);
  defsubr (&Sgowl_output_profiles);
  defsubr (&Sgowl_add_output_profile);
  defsubr (&Sgowl_remove_output_profile);
  defsubr (&Sgowl_set_monitor_config);
  defsubr (&Sgowl_monitor_hdr_capable_p);
  defsubr (&Sgowl_monitor_hdr_display_capable_p);
  defsubr (&Sgowl_monitor_hdr_p);
  defsubr (&Sgowl_set_monitor_hdr);
  defsubr (&Sgowl_apply_monitor_configs);
  defsubr (&Sgowl_config_problems);
  defsubr (&Sgowl_start_ipc);
  defsubr (&Sgowl_stop_ipc);
  defsubr (&Sgowl_ipc_socket);
  defsubr (&Sgowl_switch_keyboard_layout);
  defsubr (&Sgowl_keyboard_layout);
  defsubr (&Sgowl_focus_direction);
  defsubr (&Sgowl_focus_urgent);
  defsubr (&Sgowl_focus_last);
  defsubr (&Sgowl_set_outputs_powered);
  defsubr (&Sgowl_outputs_powered_off_p);
  defsubr (&Sgowl_pointer_confine);
  defsubr (&Sgowl_pointer_confine_client);
  defsubr (&Sgowl_client_sticky_p);
  defsubr (&Sgowl_set_client_sticky);
  defsubr (&Sgowl_add_keybind_ex);
  defsubr (&Sgowl_add_mousebind);
  defsubr (&Sgowl_remove_mousebind);
  defsubr (&Sgowl_list_mousebinds);
  defsubr (&Sgowl_add_gesture);
  defsubr (&Sgowl_list_gestures);
  defsubr (&Sgowl_add_input_setting);
  defsubr (&Sgowl_apply_input_config);
  defsubr (&Sgowl_register_layout);
  defsubr (&Sgowl_unregister_layout);
  cmacs_gowl_lisp_layouts = Qnil;
  staticpro (&cmacs_gowl_lisp_layouts);

  /* Modules */
  defsubr (&Sgowl_run_command);
  defsubr (&Sgowl_gabbrev_register_type);
  defsubr (&Sgowl_gabbrev_unregister_type);
  defsubr (&Sgowl_load_module);
  defsubr (&Sgowl_list_modules);
  defsubr (&Sgowl_load_modules_from_dir);
  defsubr (&Sgowl_enable_module);
  defsubr (&Sgowl_disable_module);
  defsubr (&Sgowl_configure_module);

  /* Wallpaper */
  defsubr (&Sgowl_set_wallpaper);
  defsubr (&Sgowl_wallpaper_info);
  defsubr (&Sgowl_set_output_wallpaper);
  defsubr (&Sgowl_set_client_alpha);
  defsubr (&Sgowl_client_pinned_alpha);
  defsubr (&Sgowl_set_all_alpha);
  defsubr (&Sgowl_set_focused_alpha);
  defsubr (&Sgowl_set_unfocused_alpha);
  defsubr (&Sgowl_alpha_info);
  defsubr (&Sgowl_set_gaps);
  defsubr (&Sgowl_gaps_info);
  defsubr (&Sgowl_configure_screenlock);
  defsubr (&Sgowl_scratchpad_toggle);
  defsubr (&Sgowl_usable_area);
  defsubr (&Sgowl_frame_origin);
  defsubr (&Sgowl_bar_enable);
  defsubr (&Sgowl_bar_plugins);
  defsubr (&Sgowl_bar_widgets);
  defsubr (&Sgowl_bar_plugin_load);
  defsubr (&Sgowl_bar_plugin_unload);
  defsubr (&Sgowl_bar_plugin_reload);
  defsubr (&Sgowl_bar_quarantined);
  defsubr (&Sgowl_bar_plugin_clear);
  defsubr (&Sgowl_bar_panel);
  defsubr (&Sgowl_bar_notify);
  defsubr (&Sgowl_bar_dismiss);
  defsubr (&Sgowl_bar_disable);
  defsubr (&Sgowl_bar_configure);
  defsubr (&Sgowl_bar_redraw);
  defsubr (&Sgowl_bar_set_title);

  /* Swap / Zoom */
  defsubr (&Sgowl_swap_clients);
  defsubr (&Sgowl_zoom_client);

  /* Cursor / Keyboard */
  defsubr (&Sgowl_cursor_mode);
  defsubr (&Sgowl_set_cursor_mode);
  defsubr (&Sgowl_keyboard_repeat_rate);
  defsubr (&Sgowl_set_keyboard_repeat_rate);
  defsubr (&Sgowl_keyboard_repeat_delay);
  defsubr (&Sgowl_set_keyboard_repeat_delay);

  /* IPC */
  defsubr (&Sgowl_ipc_push_event);

  /* Input injection */
  defsubr (&Sgowl_send_key);
  defsubr (&Sgowl_send_text);
  defsubr (&Sgowl_send_mouse_move);
  defsubr (&Sgowl_send_mouse_button);
  defsubr (&Sgowl_send_scroll);

  /* Screenshots */
  defsubr (&Sgowl_screenshot_monitor);
  defsubr (&Sgowl_screenshot_client);
  defsubr (&Sgowl_stage_available_p);
  defsubr (&Sgowl_stage_spawn);
  defsubr (&Sgowl_stage_pid);
  defsubr (&Sgowl_stage_forget_pid);
  defsubr (&Sgowl_stage_client);
  defsubr (&Sgowl_present_client);
  defsubr (&Sgowl_staged_clients);
  defsubr (&Sgowl_client_staged_p);
  defsubr (&Sgowl_stage_info);
  defsubr (&Sgowl_stage_resize);
  defsubr (&Sgowl_stage_ready);
  defsubr (&Sgowl_stage_pointer);
  defsubr (&Sgowl_client_type_text);
  defsubr (&Sgowl_client_send_key);
  defsubr (&Sgowl_screenshot_region);

  /* Clipboard */
  defsubr (&Sgowl_clipboard_get);
  defsubr (&Sgowl_clipboard_transient_p);
  defsubr (&Sgowl_clipboard_set);
  defsubr (&Sgowl_clipboard_get_data);
  defsubr (&Sgowl_clipboard_mime_types);
  defsubr (&Sgowl_clipboard_snapshot);
  defsubr (&Sgowl_clipboard_restore);
  defsubr (&Sgowl_primary_selection_get);
  defsubr (&Sgowl_primary_selection_set);

  /* Bar / Layer surface */
  defsubr (&Sgowl_bar_height);
  defsubr (&Sgowl_set_bar_height);
  defsubr (&Sgowl_bar_visible_p);
  defsubr (&Sgowl_set_bar_visible);
  defsubr (&Sgowl_list_layer_surfaces);
  defsubr (&Sgowl_layer_surface_info);

  /* Process info */
  defsubr (&Sgowl_client_process_info);

  /* Rounded corners */
  defsubr (&Sgowl_set_corner_radius);
  defsubr (&Sgowl_corner_radius);

  /* Clipboard sync */
  defsubr (&Sgowl_clipboard_watch);
  defsubr (&Sgowl_clipboard_unwatch);

  /* Screenshot & Recording (high-level) */
  defsubr (&Sgowl_screenshot);
  defsubr (&Sgowl_screenshot_save_png);
  defsubr (&Sgowl_screenshot_all);
  defsubr (&Sgowl_record_start);
  defsubr (&Sgowl_record_stop);
  defsubr (&Sgowl_recording_p);
}

void
init_cmacs_gowl (void)
{
  Lisp_Object hook, function;

  /* main() started the compositor for --gowl before Lisp existed.  The
     dispatch thread is running already; what is left is the Lisp half,
     which nothing else brings up: cmacs.el is loaded by whoever wants
     it, so it cannot be what switches the mode on.  */
  gowl_early_started = cmacs_gowl_compositor != NULL;
  if (!gowl_early_started || noninteractive)
    return;

  /* Last on the hook, so an init file that sets the mode up on the same
     hook has done so first.  */
  hook = intern_c_string ("after-init-hook");
  function = intern_c_string ("cmacs-gowl--auto-enable");
  if (NILP (Ffboundp (function)))
    Fautoload (function, build_string ("cmacs-gowl"), Qnil, Qnil, Qnil);
  if (NILP (Fboundp (hook)))
    return;
  Fset (hook, nconc2 (Fcopy_sequence (Fsymbol_value (hook)),
                      list1 (function)));
}

#endif /* HAVE_CMACS_GOWL */
